// Welcome to Diri (welcome*.odin): the system's Reduce Motion setting and playing the intro's
// sound and the welcome's UI sounds. The sounds are synthesized in welcome_intro.odin and
// welcome_sounds.odin; this only hands the samples to AVAudioEngine.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#include <dlfcn.h>
#include <stdbool.h>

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

static AVAudioEngine *g_engine;
static AVAudioPlayerNode *g_player;

// `samples` is interleaved stereo float32. Copied, so the caller may free it afterwards.
bool diri_os_audio_play(const float *samples, int frames, double rate, float volume) {
    if (frames <= 0 || !welcome_avfoundation_handle()) return false;
    Class cls_fmt = NSClassFromString(@"AVAudioFormat");
    Class cls_buf = NSClassFromString(@"AVAudioPCMBuffer");
    Class cls_eng = NSClassFromString(@"AVAudioEngine");
    Class cls_ply = NSClassFromString(@"AVAudioPlayerNode");
    if (!cls_fmt || !cls_buf || !cls_eng || !cls_ply) return false;
    AVAudioFormat *fmt = [[cls_fmt alloc] initStandardFormatWithSampleRate:rate channels:2];
    AVAudioPCMBuffer *buf = [[cls_buf alloc] initWithPCMFormat:fmt frameCapacity:(AVAudioFrameCount)frames];
    if (!buf) return false;
    buf.frameLength = (AVAudioFrameCount)frames;
    float *l = buf.floatChannelData[0];
    float *r = buf.floatChannelData[1];
    for (int i = 0; i < frames; i++) {
        l[i] = samples[i * 2];
        r[i] = samples[i * 2 + 1];
    }
    g_engine = [[cls_eng alloc] init];
    g_player = [[cls_ply alloc] init];
    [g_engine attachNode:g_player];
    [g_engine connect:g_player to:g_engine.mainMixerNode format:fmt];
    g_engine.mainMixerNode.outputVolume = volume;
    NSError *err = nil;
    if (![g_engine startAndReturnError:&err]) {
        g_engine = nil;
        g_player = nil;
        return false;
    }
    [g_player scheduleBuffer:buf completionHandler:nil];
    [g_player play];
    return true;
}

void diri_os_audio_set_volume(float volume) {
    if (g_engine) g_engine.mainMixerNode.outputVolume = volume;
}

void diri_os_audio_stop(void) {
    if (g_player) [g_player stop];
    if (g_engine) [g_engine stop];
    g_player = nil;
    g_engine = nil;
}

// UI sounds: one engine kept running while the window is open, four players taken in turn so a
// quick second sound never cuts the first.
static AVAudioEngine *g_sfx;
static AVAudioPlayerNode *g_sfx_players[4];
static AVAudioFormat *g_sfx_fmt;
static int g_sfx_next;

bool diri_os_sfx_play(const float *samples, int frames, double rate, float volume) {
    if (frames <= 0 || !welcome_avfoundation_handle()) return false;
    Class cls_fmt = NSClassFromString(@"AVAudioFormat");
    Class cls_buf = NSClassFromString(@"AVAudioPCMBuffer");
    Class cls_eng = NSClassFromString(@"AVAudioEngine");
    Class cls_ply = NSClassFromString(@"AVAudioPlayerNode");
    if (!cls_fmt || !cls_buf || !cls_eng || !cls_ply) return false;
    if (!g_sfx) {
        g_sfx_fmt = [[cls_fmt alloc] initStandardFormatWithSampleRate:rate channels:2];
        g_sfx = [[cls_eng alloc] init];
        for (int i = 0; i < 4; i++) {
            g_sfx_players[i] = [[cls_ply alloc] init];
            [g_sfx attachNode:g_sfx_players[i]];
            [g_sfx connect:g_sfx_players[i] to:g_sfx.mainMixerNode format:g_sfx_fmt];
        }
        NSError *err = nil;
        if (![g_sfx startAndReturnError:&err]) {
            g_sfx = nil;
            return false;
        }
    }
    AVAudioPCMBuffer *buf = [[cls_buf alloc] initWithPCMFormat:g_sfx_fmt frameCapacity:(AVAudioFrameCount)frames];
    if (!buf) return false;
    buf.frameLength = (AVAudioFrameCount)frames;
    float *l = buf.floatChannelData[0];
    float *r = buf.floatChannelData[1];
    for (int i = 0; i < frames; i++) {
        l[i] = samples[i * 2];
        r[i] = samples[i * 2 + 1];
    }
    AVAudioPlayerNode *p = g_sfx_players[g_sfx_next];
    g_sfx_next = (g_sfx_next + 1) % 4;
    [p stop];
    p.volume = volume;
    [p scheduleBuffer:buf completionHandler:nil];
    [p play];
    return true;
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

// What the shared platform layer (../diri-odin/src/platform_macos.m) does not offer and this
// program must not add there: the system's Reduce Motion setting, quitting, and playing the
// intro's sound. The sound itself is synthesized in intro.odin; this only hands the samples to
// AVAudioEngine.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#include <stdbool.h>

bool dob_reduce_motion(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
}

void dob_quit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}

static AVAudioEngine *g_engine;
static AVAudioPlayerNode *g_player;

// `samples` is interleaved stereo float32. Copied, so the caller may free it afterwards.
bool dob_audio_play(const float *samples, int frames, double rate, float volume) {
    if (frames <= 0) return false;
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:(AVAudioFrameCount)frames];
    if (!buf) return false;
    buf.frameLength = (AVAudioFrameCount)frames;
    float *l = buf.floatChannelData[0];
    float *r = buf.floatChannelData[1];
    for (int i = 0; i < frames; i++) {
        l[i] = samples[i * 2];
        r[i] = samples[i * 2 + 1];
    }
    g_engine = [[AVAudioEngine alloc] init];
    g_player = [[AVAudioPlayerNode alloc] init];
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

void dob_audio_set_volume(float volume) {
    if (g_engine) g_engine.mainMixerNode.outputVolume = volume;
}

void dob_audio_stop(void) {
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

bool dob_sfx_play(const float *samples, int frames, double rate, float volume) {
    if (frames <= 0) return false;
    if (!g_sfx) {
        g_sfx_fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
        g_sfx = [[AVAudioEngine alloc] init];
        for (int i = 0; i < 4; i++) {
            g_sfx_players[i] = [[AVAudioPlayerNode alloc] init];
            [g_sfx attachNode:g_sfx_players[i]];
            [g_sfx connect:g_sfx_players[i] to:g_sfx.mainMixerNode format:g_sfx_fmt];
        }
        NSError *err = nil;
        if (![g_sfx startAndReturnError:&err]) {
            g_sfx = nil;
            return false;
        }
    }
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:g_sfx_fmt frameCapacity:(AVAudioFrameCount)frames];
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

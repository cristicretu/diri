// Plays an audio file for the chat (audio_player.odin), and reads how loud it is along its length. The
// system's frameworks for it load with the first audio file shown, not with the app.

#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include "plat/audio_wave.h"

extern bool diri_os_window_is_shown(void);

static bool audio_load(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ok = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_GLOBAL) &&
             NSClassFromString(@"AVAudioPlayer") != Nil;
    });
    return ok;
}

// ── How loud it is ───────────────────────────────────────────────────────────

static struct {
    OSStatus (*open)(CFURLRef, ExtAudioFileRef *);
    OSStatus (*get)(ExtAudioFileRef, ExtAudioFilePropertyID, UInt32 *, void *);
    OSStatus (*set)(ExtAudioFileRef, ExtAudioFilePropertyID, UInt32, const void *);
    OSStatus (*read)(ExtAudioFileRef, UInt32 *, AudioBufferList *);
    OSStatus (*close)(ExtAudioFileRef);
} p_ext;

static bool wave_load(void) {
    static bool ok = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
        if (!h) return;
        p_ext.open = dlsym(h, "ExtAudioFileOpenURL");
        p_ext.get = dlsym(h, "ExtAudioFileGetProperty");
        p_ext.set = dlsym(h, "ExtAudioFileSetProperty");
        p_ext.read = dlsym(h, "ExtAudioFileRead");
        p_ext.close = dlsym(h, "ExtAudioFileDispose");
        ok = p_ext.open && p_ext.get && p_ext.set && p_ext.read && p_ext.close;
    });
    return ok;
}

static bool wave_read(const char *path, Wave_In *in, double *rate) {
    if (!wave_load()) return false;
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:[NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)]];
        ExtAudioFileRef f = NULL;
        if (p_ext.open((__bridge CFURLRef)url, &f) != noErr || !f) return false;
        AudioStreamBasicDescription src = {0};
        UInt32 size = sizeof src;
        bool ok = p_ext.get(f, kExtAudioFileProperty_FileDataFormat, &size, &src) == noErr && src.mSampleRate > 0 && src.mChannelsPerFrame > 0;
        // All its channels, as they are: making one of them here would leave out the right one.
        UInt32 ch = ok ? src.mChannelsPerFrame : 1;
        AudioStreamBasicDescription to = {
            .mSampleRate = src.mSampleRate, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 2 * ch, .mFramesPerPacket = 1, .mBytesPerFrame = 2 * ch, .mChannelsPerFrame = ch, .mBitsPerChannel = 16,
        };
        ok = ok && p_ext.set(f, kExtAudioFileProperty_ClientDataFormat, sizeof to, &to) == noErr;
        enum { FRAMES = 16384 };
        int16_t *buf = ok ? malloc((size_t)FRAMES * ch * 2) : NULL;
        ok = ok && buf;
        in->per = (uint32_t)fmax(1, src.mSampleRate / 100);
        *rate = src.mSampleRate;
        while (ok) {
            AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{.mNumberChannels = ch, .mDataByteSize = FRAMES * ch * 2, .mData = buf}}};
            UInt32 n = FRAMES;
            if (p_ext.read(f, &n, &list) != noErr || n == 0) break; // a file cut short has what came before
            if (ch > 1) for (UInt32 i = 0; i < n; i++) { // the loudest of them
                int16_t top = buf[i * ch];
                for (UInt32 c = 1; c < ch; c++) if (abs(buf[i * ch + c]) > abs(top)) top = buf[i * ch + c];
                buf[i] = top;
            }
            ok = wave_take(in, buf, n);
        }
        free(buf);
        p_ext.close(f);
        return ok;
    }
}

static void wave_later(const char *path, uint64_t key) {
    char *own = strdup(path);
    if (own) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        wave_job(own, key);
        free(own);
    });
}

// ── The player ───────────────────────────────────────────────────────────────

static AVAudioPlayer *g_aud = nil;
static bool g_aud_want = false; // it should be playing; when it isn't, it came to its end
static bool g_aud_failed = false; // there is nothing to play it on
static id g_aud_gone_obs = nil;

void diri_os_afile_close(void) {
    @autoreleasepool {
        [g_aud stop];
        g_aud = nil;
        g_aud_want = g_aud_failed = false;
        if (g_aud_gone_obs) [NSNotificationCenter.defaultCenter removeObserver:g_aud_gone_obs];
        g_aud_gone_obs = nil;
    }
}

bool diri_os_afile_open(const char *path) {
    diri_os_afile_close();
    if (!path || !path[0] || !audio_load()) return false;
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:[NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)]];
        g_aud = [[(id)NSClassFromString(@"AVAudioPlayer") alloc] initWithContentsOfURL:url error:NULL];
        if (!g_aud || !(g_aud.duration > 0)) { g_aud = nil; return false; }
        if (NSApp.windows.count == 0) g_aud.volume = 0; // headless: nobody asked to hear it
        // It goes on behind another window, minimised or with the app hidden, as music does. Once the
        // window is closed there is nothing left to stop it with.
        g_aud_gone_obs = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidChangeOcclusionStateNotification
                                                                         object:nil
                                                                          queue:NSOperationQueue.mainQueue
                                                                     usingBlock:^(NSNotification *note) {
            NSWindow *w = note.object;
            if (diri_os_window_is_shown() || NSApp.isHidden || w.isMiniaturized) return;
            g_aud_want = false;
            [g_aud pause];
        }];
        return true;
    }
}

void diri_os_afile_play(bool on) {
    g_aud_failed = false;
    g_aud_want = on && g_aud != nil;
    if (!on) [g_aud pause];
    else if (g_aud && ![g_aud play]) {
        g_aud_want = false;
        g_aud_failed = true;
    }
}

void diri_os_afile_seek_ms(double ms) {
    if (!g_aud) return;
    // At the very end it would start over by itself.
    g_aud.currentTime = fmax(0, fmin(ms / 1000, g_aud.duration - 0.02));
}

// `ended`: it has played to its end since it was started. `failed`: it couldn't start. Each is said once.
void diri_os_afile_poll(double *at_ms, double *dur_ms, bool *playing, bool *ended, bool *failed) {
    *failed = g_aud_failed;
    g_aud_failed = false;
    bool on = g_aud.isPlaying;
    *ended = g_aud_want && !on;
    if (*ended) g_aud_want = false;
    *playing = on;
    *at_ms = g_aud.currentTime * 1000;
    *dur_ms = g_aud.duration * 1000;
}

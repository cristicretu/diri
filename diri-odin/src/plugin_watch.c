// Says when something in a folder changes, however deep, for `diri.on("files")` (plugin_calls.odin).
// The folder doesn't have to be there: it is watched from when it comes, and again after it went.
//
//   macOS    FSEvents, and kqueue on the folder itself
//   Linux    inotify, on the folder and each folder in it
//   Windows  ReadDirectoryChangesW
//
// Linux and Windows can only watch what is there, so until it comes they watch the nearest folder
// above it, for a new folder in that one.
//
// `changed` runs on a thread of the watcher's own: once when it has begun, for what was written
// before, and once for changes that come together. Never after diri_folder_watch_stop has returned.

#if defined(_WIN32)
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#elif defined(__linux__)
#define _GNU_SOURCE
#endif
#include <stdint.h>
#include <stdlib.h>

typedef void (*Changed)(void *user);
typedef struct Watch Watch;

#define TOGETHER_MS 150 // a program that writes a few files at once is one change

Watch *diri_folder_watch_start(const char *path, Changed changed, void *user); // NULL: it can't be watched
void diri_folder_watch_stop(Watch *w);

#if defined(__APPLE__)

#include <CoreServices/CoreServices.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// FSEvents mostly misses a folder that goes soon after it came, so the folder itself is held open to say so.
typedef struct {
    Watch *w;
    dispatch_source_t gone;
    int fd;
} Held;

struct Watch {
    FSEventStreamRef stream;
    dispatch_queue_t queue;
    Held *held; // the queue's own. NULL: the folder isn't there
    Changed changed;
    void *user;
    char path[PATH_MAX]; // without links
};

static void hold(Watch *w);

static void closed(void *arg) {
    Held *h = arg;
    close(h->fd);
    free(h);
}

static void let_go(void *arg) {
    Watch *w = arg;
    if (!w->held) return;
    dispatch_source_cancel(w->held->gone); // `closed` comes last
    dispatch_release(w->held->gone);
    w->held = NULL;
}

static void went(void *arg) {
    Watch *w = ((Held *)arg)->w;
    let_go(w);
    hold(w); // there may be another by now
    w->changed(w->user);
}

// It says so from now on. Did it go just before?
static void holding(void *arg) {
    Held *h = arg;
    struct stat now, own;
    if (stat(h->w->path, &now) != 0 || fstat(h->fd, &own) != 0 || now.st_ino != own.st_ino || now.st_dev != own.st_dev) went(h);
}

static void hold(Watch *w) {
    if (w->held) return;
    Held *h = malloc(sizeof *h);
    if (!h) return;
    *h = (Held){w, NULL, open(w->path, O_EVTONLY | O_CLOEXEC)};
    if (h->fd >= 0) h->gone = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)h->fd, DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE, w->queue);
    if (!h->gone) {
        if (h->fd >= 0) close(h->fd);
        free(h);
        return;
    }
    w->held = h;
    dispatch_set_context(h->gone, h);
    dispatch_source_set_registration_handler_f(h->gone, holding);
    dispatch_source_set_event_handler_f(h->gone, went);
    dispatch_source_set_cancel_handler_f(h->gone, closed);
    dispatch_resume(h->gone);
}

static void on_events(ConstFSEventStreamRef s, void *info, size_t n, void *paths, const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    (void)s, (void)n, (void)paths, (void)flags, (void)ids;
    Watch *w = info;
    hold(w);
    w->changed(w->user);
}

static void begun(void *arg) {
    Watch *w = arg;
    hold(w);
    w->changed(w->user);
}

// FSEvents goes by the path without links in it, and only finds that out itself for a folder that is there.
static void without_links(const char *path, char out[PATH_MAX]) {
    char above[PATH_MAX], real[PATH_MAX];
    strlcpy(above, path, sizeof above);
    while (!realpath(above, real)) {
        char *slash = strrchr(above, '/');
        if (!slash || slash == above) {
            strlcpy(out, path, PATH_MAX);
            return;
        }
        *slash = 0;
    }
    snprintf(out, PATH_MAX, "%s%s", real, path + strlen(above));
}

Watch *diri_folder_watch_start(const char *path, Changed changed, void *user) {
    Watch *w = calloc(1, sizeof *w);
    if (!w) return NULL;
    w->changed = changed;
    w->user = user;
    without_links(path, w->path);
    CFStringRef p = CFStringCreateWithFileSystemRepresentation(NULL, w->path);
    CFArrayRef list = p ? CFArrayCreate(NULL, (const void **)&p, 1, &kCFTypeArrayCallBacks) : NULL;
    if (list) {
        FSEventStreamContext ctx = {.info = w};
        w->queue = dispatch_queue_create("diri.plugin.files", DISPATCH_QUEUE_SERIAL);
        w->stream = FSEventStreamCreate(NULL, on_events, &ctx, list, kFSEventStreamEventIdSinceNow, TOGETHER_MS / 1000.0, kFSEventStreamCreateFlagWatchRoot); // and when the folder itself comes or goes
    }
    if (list) CFRelease(list);
    if (p) CFRelease(p);
    if (w->stream) {
        FSEventStreamSetDispatchQueue(w->stream, w->queue);
        if (FSEventStreamStart(w->stream)) {
            dispatch_async_f(w->queue, w, begun);
            return w;
        }
        FSEventStreamInvalidate(w->stream);
        FSEventStreamRelease(w->stream);
    }
    if (w->queue) dispatch_release(w->queue);
    free(w);
    return NULL;
}

void diri_folder_watch_stop(Watch *w) {
    if (!w) return;
    FSEventStreamStop(w->stream);
    FSEventStreamInvalidate(w->stream);
    dispatch_sync_f(w->queue, w, let_go); // after one that was already running
    FSEventStreamRelease(w->stream);
    dispatch_release(w->queue);
    free(w);
}

#elif defined(__linux__)

#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <unistd.h>

#define FOLDERS_MAX 4096
#define DEPTH_MAX 8
#define EVENTS (IN_CREATE | IN_CLOSE_WRITE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW | IN_EXCL_UNLINK)

typedef struct { int wd, depth; char *path; } Folder;

struct Watch {
    int stop;
    pthread_t thread;
    Changed changed;
    void *user;
    char *path;
    // The thread's own from here on.
    int events, root; // the folder's number. -1: it isn't there
    int heard, look;  // something changed; the folder came or went
    char next[NAME_MAX + 1]; // while it isn't there: what has to come in the folder above
    Folder *folders;
    int n, cap;
};

// The folder and those in it. Asked again for one it knows, inotify gives the same number.
static void add_folder(Watch *w, const char *path, int depth) {
    if (depth > DEPTH_MAX || w->n >= FOLDERS_MAX) return;
    int wd = inotify_add_watch(w->events, path, depth == 0 ? EVENTS & ~IN_DONT_FOLLOW : EVENTS);
    if (wd < 0) return;
    int i = 0;
    while (i < w->n && w->folders[i].wd != wd) i++;
    char *own = strdup(path);
    if (!own) return;
    if (i < w->n) {
        free(w->folders[i].path);
    } else {
        if (w->n == w->cap) {
            Folder *more = realloc(w->folders, sizeof(Folder) * (size_t)(w->cap ? w->cap * 2 : 64));
            if (!more) { free(own); return; }
            w->folders = more;
            w->cap = w->cap ? w->cap * 2 : 64;
        }
        w->n++;
    }
    w->folders[i] = (Folder){wd, depth, own};
    DIR *d = opendir(path);
    if (!d) return;
    for (struct dirent *e; (e = readdir(d));) {
        if (e->d_name[0] == '.' && (!e->d_name[1] || (e->d_name[1] == '.' && !e->d_name[2]))) continue;
        char sub[PATH_MAX];
        struct stat st;
        if (snprintf(sub, sizeof sub, "%s/%s", path, e->d_name) >= (int)sizeof sub) continue;
        if (e->d_type == DT_UNKNOWN ? lstat(sub, &st) == 0 && S_ISDIR(st.st_mode) : e->d_type == DT_DIR) add_folder(w, sub, depth + 1);
    }
    closedir(d);
}

static int is_folder(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

// Watches the folder, or the nearest one above it while it isn't there. True: it is.
static int aim(Watch *w) {
    for (int i = 0; i < w->n; i++) free(w->folders[i].path);
    w->n = 0;
    w->root = -1;
    w->heard = w->look = 0;
    if (w->events >= 0) close(w->events); // and every watch with it
    w->events = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    char at[PATH_MAX];
    if (w->events < 0 || snprintf(at, sizeof at, "%s", w->path) >= (int)sizeof at) return 0;
    int parent_wd = -1;
    for (int tries = 0; tries < 32; tries++) {
        if (parent_wd >= 0) {
            inotify_rm_watch(w->events, parent_wd);
            parent_wd = -1;
        }
        if (is_folder(w->path)) {
            add_folder(w, w->path, 0);
            if (w->n) w->root = w->folders[0].wd;
            if (w->n || is_folder(w->path)) return 1;
        }
        size_t whole = strlen(w->path);
        char *slash;
        memcpy(at, w->path, whole + 1);
        do {
            slash = strrchr(at, '/');
            if (!slash || slash == at) return 0;
            *slash = 0;
        } while (!is_folder(at));
        const char *name = w->path + (slash - at) + 1;
        size_t len = strcspn(name, "/");
        if (len > NAME_MAX) return 0;
        memcpy(w->next, name, len);
        w->next[len] = 0;
        parent_wd = inotify_add_watch(w->events, at, IN_CREATE | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR);
        if (parent_wd < 0) return 0;
        memcpy(at, w->path, whole + 1);
        at[(name - w->path) + len] = 0;
        if (!is_folder(at)) return 0; // or else it came just now
    }
    return 0;
}

// Reads what has come. False: nothing had.
static int take_events(Watch *w) {
    _Alignas(struct inotify_event) char buf[16 << 10];
    ssize_t n = read(w->events, buf, sizeof buf);
    if (n <= 0) return 0;
    for (char *p = buf; p < buf + n;) {
        struct inotify_event *e = (struct inotify_event *)p;
        p += sizeof *e + e->len;
        if (w->root < 0) { // the folder above: what came is on the way there, or this one went too
            if (!e->len || strcmp(e->name, w->next) == 0) w->look = 1;
            continue;
        }
        w->heard = 1;
        if (e->mask & IN_Q_OVERFLOW) w->look = 1; // more came than it keeps: folders may have been among it
        if (e->wd == w->root && (e->mask & (IN_DELETE_SELF | IN_MOVE_SELF | IN_IGNORED))) w->look = 1;
        for (int i = 0; i < w->n; i++) {
            if (w->folders[i].wd != e->wd) continue;
            if (e->mask & IN_IGNORED) {
                free(w->folders[i].path);
                w->folders[i] = w->folders[--w->n];
            } else if ((e->mask & IN_ISDIR) && (e->mask & (IN_CREATE | IN_MOVED_TO)) && e->len) {
                char sub[PATH_MAX];
                int depth = w->folders[i].depth + 1;
                if (snprintf(sub, sizeof sub, "%s/%s", w->folders[i].path, e->name) < (int)sizeof sub) add_folder(w, sub, depth);
            }
            break;
        }
    }
    return 1;
}

static void *watching(void *arg) {
    Watch *w = arg;
    aim(w);
    w->changed(w->user);
    for (;;) {
        struct pollfd fds[2] = {{.fd = w->events, .events = POLLIN}, {.fd = w->stop, .events = POLLIN}};
        if (poll(fds, 2, -1) < 0 && errno != EINTR) break;
        if (fds[1].revents) break;
        if (!take_events(w) || !(w->heard || w->look)) continue;
        if (poll(&fds[1], 1, TOGETHER_MS) > 0) break;
        while (take_events(w)) {}
        int tell = w->heard;
        w->heard = 0;
        if (w->look && aim(w)) tell = 1;
        if (tell) w->changed(w->user);
    }
    return NULL;
}

static void let_go(Watch *w) {
    if (w->events >= 0) close(w->events);
    if (w->stop >= 0) close(w->stop);
    for (int i = 0; i < w->n; i++) free(w->folders[i].path);
    free(w->folders);
    free(w->path);
    free(w);
}

Watch *diri_folder_watch_start(const char *path, Changed changed, void *user) {
    Watch *w = calloc(1, sizeof *w);
    if (!w) return NULL;
    *w = (Watch){.events = -1, .root = -1, .changed = changed, .user = user, .path = strdup(path), .stop = eventfd(0, EFD_CLOEXEC)};
    if (!w->path || w->stop < 0 || pthread_create(&w->thread, NULL, watching, w) != 0) {
        let_go(w);
        return NULL;
    }
    return w;
}

void diri_folder_watch_stop(Watch *w) {
    if (!w) return;
    uint64_t one = 1;
    ssize_t n = write(w->stop, &one, sizeof one);
    (void)n;
    pthread_join(w->thread, NULL);
    let_go(w);
}

#else

#define WIN32_LEAN_AND_MEAN
#include <wchar.h>
#include <windows.h>

#define PATH_ROOM 1024

struct Watch {
    HANDLE stop, thread;
    Changed changed;
    void *user;
    wchar_t path[PATH_ROOM];
    // The thread's own from here on.
    HANDLE dir; // the folder, or the nearest one above it while it isn't there
    OVERLAPPED over;
    DWORD buf[4096];
};

static int is_folder(const wchar_t *path) {
    DWORD a = GetFileAttributesW(path);
    return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY);
}

// Opened so that whoever owns it can still rename and delete it, and what is in it.
static HANDLE open_folder(const wchar_t *path) {
    return CreateFileW(path, FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, NULL);
}

// Opens the folder, or the nearest one above it while it isn't there, whose next one on the way is
// written to `next`. True: it is there.
static int aim(Watch *w, wchar_t next[PATH_ROOM]) {
    if (w->dir != INVALID_HANDLE_VALUE) CloseHandle(w->dir);
    w->dir = is_folder(w->path) ? open_folder(w->path) : INVALID_HANDLE_VALUE;
    if (w->dir != INVALID_HANDLE_VALUE) return 1;
    wchar_t at[PATH_ROOM];
    wcscpy_s(at, PATH_ROOM, w->path);
    while (w->dir == INVALID_HANDLE_VALUE) {
        wcscpy_s(next, PATH_ROOM, at);
        size_t n = wcslen(at);
        while (n > 0 && at[n - 1] != L'\\' && at[n - 1] != L'/') n--;
        if (n < 4) break; // C:\ is as far as it goes
        at[n - 1] = 0;
        if (is_folder(at)) w->dir = open_folder(at);
    }
    return 0;
}

static DWORD WINAPI watching(LPVOID arg) {
    Watch *w = arg;
    HANDLE either[2] = {w->stop, w->over.hEvent};
    const DWORD what = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE;
    wchar_t next[PATH_ROOM];
    int tell = 1;    // it has begun
    int hurried = 0; // looked again without waiting: once, or a folder it may not open would keep it busy
    for (;;) {
        int there = aim(w, next);
        for (;;) {
            DWORD n;
            ResetEvent(w->over.hEvent);
            int on = w->dir != INVALID_HANDLE_VALUE && ReadDirectoryChangesW(w->dir, w->buf, sizeof w->buf, there, there ? what : FILE_NOTIFY_CHANGE_DIR_NAME, NULL, &w->over, NULL);
            // Said once it is being watched, so that nothing falls in between.
            if (tell) w->changed(w->user);
            tell = 0;
            if (!on) {
                if (there && !is_folder(w->path)) break; // it went just now
                WaitForSingleObject(w->stop, INFINITE);  // a drive that can't be watched
                return 0;
            }
            int came = !there && !hurried && is_folder(next); // between looking and watching
            hurried = came;
            if (came || WaitForMultipleObjects(2, either, FALSE, INFINITE) != WAIT_OBJECT_0 + 1) {
                CancelIoEx(w->dir, &w->over);
                GetOverlappedResult(w->dir, &w->over, &n, TRUE); // the system is done with `buf`
                if (!came) return 0;
                break;
            }
            int went = !GetOverlappedResult(w->dir, &w->over, &n, FALSE);
            // Windows keeps what comes meanwhile for the next read, which then returns at once.
            if (WaitForSingleObject(w->stop, TOGETHER_MS) == WAIT_OBJECT_0) return 0;
            tell = there;
            if (went || !there) break;
        }
        if (!there && is_folder(w->path)) tell = 1;
    }
}

static void let_go(Watch *w) {
    if (w->thread) CloseHandle(w->thread);
    if (w->stop) CloseHandle(w->stop);
    if (w->over.hEvent) CloseHandle(w->over.hEvent);
    if (w->dir != INVALID_HANDLE_VALUE) CloseHandle(w->dir);
    free(w);
}

Watch *diri_folder_watch_start(const char *path, Changed changed, void *user) {
    Watch *w = calloc(1, sizeof *w);
    if (!w) return NULL;
    w->changed = changed;
    w->user = user;
    w->dir = INVALID_HANDLE_VALUE;
    w->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    w->over.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    int known = MultiByteToWideChar(CP_UTF8, 0, path, -1, w->path, PATH_ROOM) > 0;
    if (known && w->stop && w->over.hEvent) w->thread = CreateThread(NULL, 64 * 1024, watching, w, 0, NULL);
    if (w->thread) return w;
    let_go(w);
    return NULL;
}

void diri_folder_watch_stop(Watch *w) {
    if (!w) return;
    SetEvent(w->stop);
    WaitForSingleObject(w->thread, INFINITE);
    let_go(w);
}

#endif

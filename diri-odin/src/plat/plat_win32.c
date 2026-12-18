// The Windows window. It keeps a normal window's style, so snapping, shadows, rounded corners and
// the system's animations are Windows' own; only the title bar is ours (WM_NCCALCSIZE gives the
// app its strip, WM_NCHITTEST says which part is which button).

#define COBJMACROS
#define INITGUID
#include "win_io.h"
#include "plat.h"
#include "plat_thread.h"

#include <dwmapi.h>
#include <imm.h>
#include <math.h>
#include <ole2.h>
#include <psapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windowsx.h>

extern double g_gfx_min_frame_ms; // plat_d3d.cpp: what one frame must last while nobody sees them
// plat_d3d.cpp: the swap chain's room for the next frame, waited for here with the messages.
void *gfx_wait_handle(void);
void gfx_took_slot(void);
bool gfx_slot_ready(void);
void gfx_slot_give_up(void);
bool gfx_promote(void); // swaps in the background hardware device once ready
extern int32_t g_plat_display_hz;    // plat_common.c
extern double g_plat_frame_wait_ms;

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

static HWND g_hwnd;
static HANDLE g_wake;
static float g_device_scale = 1;
static bool g_open, g_maximized, g_fullscreen, g_focused, g_quit, g_tracking, g_nc_tracking, g_system_dark;
static DWORD g_main_thread;
static UINT g_notice_msg;

void plat_set_main_thread(void) { g_main_thread = GetCurrentThreadId(); }
bool plat_is_main_thread(void) { return GetCurrentThreadId() == g_main_thread; }
void win_wake(void) { if (g_wake) SetEvent(g_wake); }
void diri_os_quit(void) { g_quit = true; win_wake(); } // as closing the window does

float diri_os_footprint_mb(void) {
    PROCESS_MEMORY_COUNTERS_EX c = {.cb = sizeof c};
    GetProcessMemoryInfo(GetCurrentProcess(), (PROCESS_MEMORY_COUNTERS *)&c, sizeof c);
    return (float)((double)c.PrivateUsage / 1048576.0);
}

bool diri_os_reduce_motion(void) {
    BOOL on = TRUE;
    return SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &on, 0) && !on;
}

static void read_dark(void) {
    DWORD light = 1, n = sizeof light;
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", L"AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &light, &n);
    g_system_dark = light == 0;
}
bool win_system_dark(void) {
    static bool read;
    if (!read) { read = true; read_dark(); }
    return g_system_dark;
}

void win_set_cursor(int32_t kind) {
    POINT p;
    if (g_hwnd && GetCursorPos(&p) && WindowFromPoint(p) == g_hwnd) SendMessageW(g_hwnd, WM_SETCURSOR, (WPARAM)g_hwnd, MAKELPARAM(SendMessageW(g_hwnd, WM_NCHITTEST, 0, MAKELPARAM(p.x, p.y)), 0));
    (void)kind;
}
static HCURSOR cursor_now(void) {
    static const LPCWSTR ids[] = {(LPCWSTR)IDC_ARROW, (LPCWSTR)IDC_HAND, (LPCWSTR)IDC_IBEAM, (LPCWSTR)IDC_SIZEWE, (LPCWSTR)IDC_SIZENS};
    int32_t k = plat_cursor();
    return LoadCursorW(NULL, ids[k >= 0 && k < 5 ? k : 0]);
}

void win_caption(DiriCaption *c) {
    c->style = 1;
    c->count = g_fullscreen ? 0 : 3;
    c->order[0] = 1;
    c->order[1] = 2;
    c->order[2] = 3;
    c->left = false;
    c->maximized = g_maximized;
    c->active = g_focused;
}

// ── Clipboard ────────────────────────────────────────────────────────────────

static bool clip_open(void) { // another program may hold it for a moment
    for (int i = 0; i < 10; i++) { if (OpenClipboard(g_hwnd)) return true; Sleep(5); }
    return false;
}

void win_clip_set(const char *s, int32_t len) {
    char *z = malloc((size_t)len * 2 + 1);
    if (!z) return;
    size_t n = 0;
    for (int32_t i = 0; i < len; i++) { // other programs expect both
        if (s[i] == '\n' && (i == 0 || s[i - 1] != '\r')) z[n++] = '\r';
        z[n++] = s[i];
    }
    z[n] = 0;
    wchar_t *w = win_wide(z);
    free(z);
    if (!w) return;
    size_t bytes = (wcslen(w) + 1) * sizeof(wchar_t);
    HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE, bytes);
    void *to = g ? GlobalLock(g) : NULL;
    if (!to) { if (g) GlobalFree(g); free(w); return; }
    memcpy(to, w, bytes);
    GlobalUnlock(g);
    free(w);
    if (!clip_open()) { GlobalFree(g); return; }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, g)) GlobalFree(g);
    CloseClipboard();
}

char *win_clip_get(int32_t *len) {
    *len = 0;
    char *out = NULL;
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT) || !clip_open()) return NULL;
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    const wchar_t *w = h ? GlobalLock(h) : NULL;
    if (w) {
        out = win_utf8(w, -1);
        GlobalUnlock(h);
    }
    if (out) {
        char *d = out;
        for (char *p = out; *p; p++) if (!(p[0] == '\r' && p[1] == '\n')) *d++ = *p;
        *d = 0;
        *len = (int32_t)(d - out);
    }
    CloseClipboard();
    return out;
}

static int32_t drop_names(HDROP h, char ***list) { // malloc'd UTF-8, with forward slashes
    UINT n = DragQueryFileW(h, 0xFFFFFFFF, NULL, 0);
    if (n > 256) n = 256;
    *list = calloc(n + 1, sizeof(char *));
    if (!*list) return 0;
    for (UINT i = 0; i < n; i++) {
        wchar_t w[4096];
        DragQueryFileW(h, i, w, 4096);
        for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
        (*list)[i] = win_utf8(w, -1);
    }
    return (int32_t)n;
}

int32_t win_clip_files(char *out, int32_t cap) {
    int32_t n = 0;
    out[0] = 0;
    if (!IsClipboardFormatAvailable(CF_HDROP) || !clip_open()) return 0;
    HANDLE h = GetClipboardData(CF_HDROP);
    char **list = NULL;
    int32_t count = h ? drop_names((HDROP)h, &list) : 0;
    for (int32_t i = 0; i < count; i++) {
        if (list[i] && n + (int32_t)strlen(list[i]) + 2 < cap) n += snprintf(out + n, (size_t)(cap - n), "%s%s", n ? "\n" : "", list[i]);
        free(list[i]);
    }
    free(list);
    CloseClipboard();
    return n;
}

uint8_t *win_clip_image(int32_t *len, const char **ext) {
    uint8_t *out = NULL;
    *ext = "png";
    UINT png = RegisterClipboardFormatW(L"PNG");
    if ((!IsClipboardFormatAvailable(png) && !IsClipboardFormatAvailable(CF_BITMAP)) || !clip_open()) return NULL;
    HANDLE h = GetClipboardData(png);
    void *p = h ? GlobalLock(h) : NULL;
    if (p) {
        SIZE_T size = GlobalSize(h);
        out = size && size < INT32_MAX ? malloc(size) : NULL;
        if (out) { memcpy(out, p, size); *len = (int32_t)size; }
        GlobalUnlock(h);
    } else if ((h = GetClipboardData(CF_BITMAP))) { // Windows makes one from any picture on it
        BITMAP b = {0};
        size_t count = GetObjectW(h, sizeof b, &b) && b.bmWidth > 0 && b.bmHeight > 0 ? (size_t)b.bmWidth * (size_t)b.bmHeight : 0;
        BITMAPINFO bi = {.bmiHeader = {.biSize = sizeof(BITMAPINFOHEADER), .biWidth = b.bmWidth, .biHeight = -b.bmHeight, .biPlanes = 1, .biBitCount = 32}};
        uint8_t *px = count && count < (size_t)INT32_MAX / 4 ? malloc(count * 4) : NULL;
        HDC dc = GetDC(NULL);
        if (px && GetDIBits(dc, (HBITMAP)h, 0, (UINT)b.bmHeight, px, &bi, DIB_RGB_COLORS)) {
            for (size_t i = 0; i < count; i++) { uint8_t t = px[i * 4]; px[i * 4] = px[i * 4 + 2]; px[i * 4 + 2] = t; px[i * 4 + 3] = 255; }
            out = plat_png(px, b.bmWidth, b.bmHeight, len);
        }
        ReleaseDC(NULL, dc);
        free(px);
    }
    CloseClipboard();
    return out;
}

// ── Files dropped on the window ──────────────────────────────────────────────

static bool g_drop_files;
static void drop_at(POINTL p, int32_t kind, int32_t count) {
    POINT c = {p.x, p.y};
    ScreenToClient(g_hwnd, &c);
    DiriEvent *e = plat_event(kind);
    e->x = (float)c.x / diri_os_pixel_scale();
    e->y = (float)c.y / diri_os_pixel_scale();
    e->key = count;
}
static FORMATETC g_hdrop = {CF_HDROP, NULL, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
static HRESULT STDMETHODCALLTYPE dt_query(IDropTarget *t, REFIID id, void **p) {
    bool ok = IsEqualGUID(id, &IID_IUnknown) || IsEqualGUID(id, &IID_IDropTarget);
    *p = ok ? t : NULL;
    return ok ? S_OK : E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE dt_ref(IDropTarget *t) { (void)t; return 1; }
static HRESULT STDMETHODCALLTYPE dt_over(IDropTarget *t, DWORD keys, POINTL p, DWORD *effect) {
    (void)t; (void)keys;
    *effect = g_drop_files ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (g_drop_files) drop_at(p, DIRI_EV_DRAG_UPDATE, 1); // how many comes with the drop
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE dt_enter(IDropTarget *t, IDataObject *d, DWORD keys, POINTL p, DWORD *effect) {
    g_drop_files = IDataObject_QueryGetData(d, &g_hdrop) == S_OK;
    return dt_over(t, keys, p, effect);
}
static HRESULT STDMETHODCALLTYPE dt_leave(IDropTarget *t) { (void)t; if (g_drop_files) plat_event(DIRI_EV_DRAG_LEAVE); return S_OK; }
static HRESULT STDMETHODCALLTYPE dt_drop(IDropTarget *t, IDataObject *d, DWORD keys, POINTL p, DWORD *effect) {
    (void)t; (void)keys;
    STGMEDIUM m = {0};
    int32_t n = 0;
    if (g_drop_files && IDataObject_GetData(d, &g_hdrop, &m) == S_OK) {
        char **list;
        n = drop_names((HDROP)m.hGlobal, &list);
        plat_drop_paths(list, n);
        ReleaseStgMedium(&m);
    }
    *effect = n ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    drop_at(p, n ? DIRI_EV_DROP_FILES : DIRI_EV_DRAG_LEAVE, n);
    return S_OK;
}
static IDropTargetVtbl g_drop_vtbl = {dt_query, dt_ref, dt_ref, dt_enter, dt_over, dt_leave, dt_drop};
static IDropTarget g_drop_target = {&g_drop_vtbl};
static bool g_ole_ready;

// COM/OLE and drag-drop are not needed before the window is shown; deferring them keeps ole32.dll
// and STA startup off the launch critical path.
static void ole_init(void) {
    if (g_ole_ready) return;
    g_ole_ready = true;
    OleInitialize(NULL);
    if (g_hwnd) RegisterDragDrop(g_hwnd, &g_drop_target);
}

// ── Files to pick, links, notices ────────────────────────────────────────────

void win_open_url(const char *url) {
    wchar_t *w = strstr(url, "://") || strncmp(url, "mailto:", 7) == 0 ? win_wide(url) : win_wide_path(url);
    ShellExecuteW(g_hwnd, NULL, w, NULL, NULL, SW_SHOWNORMAL);
    free(w);
}

int32_t win_pick(bool folder, char *out, int32_t cap) {
    ole_init();
    IFileOpenDialog *d = NULL;
    IShellItemArray *items = NULL;
    int32_t n = 0;
    out[0] = 0;
    if (FAILED(CoCreateInstance(&CLSID_FileOpenDialog, NULL, CLSCTX_INPROC_SERVER, &IID_IFileOpenDialog, (void **)&d))) return 0;
    DWORD o = 0;
    IFileOpenDialog_GetOptions(d, &o);
    IFileOpenDialog_SetOptions(d, o | FOS_FORCEFILESYSTEM | (folder ? FOS_PICKFOLDERS : FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST));
    if (SUCCEEDED(IFileOpenDialog_Show(d, g_hwnd)) && SUCCEEDED(IFileOpenDialog_GetResults(d, &items))) {
        DWORD count = 0;
        IShellItemArray_GetCount(items, &count);
        for (DWORD i = 0; i < count; i++) {
            IShellItem *it = NULL;
            wchar_t *w = NULL;
            if (FAILED(IShellItemArray_GetItemAt(items, i, &it))) continue;
            if (SUCCEEDED(IShellItem_GetDisplayName(it, SIGDN_FILESYSPATH, &w))) {
                for (wchar_t *p = w; *p; p++) if (*p == '\\') *p = '/';
                char *s = win_utf8(w, -1);
                if (n + (int32_t)strlen(s) + 2 < cap) n += snprintf(out + n, (size_t)(cap - n), "%s%s", n ? "\n" : "", s);
                free(s);
                CoTaskMemFree(w);
            }
            IShellItem_Release(it);
        }
        IShellItemArray_Release(items);
    }
    IFileOpenDialog_Release(d);
    return n;
}

// A notice needs an icon by the clock to come from; it is there only as long as the notice.
static char g_notice_thread[64];
static NOTIFYICONDATAW notice_data(void) { return (NOTIFYICONDATAW){.cbSize = sizeof(NOTIFYICONDATAW), .hWnd = g_hwnd, .uID = 1}; }
static void notice_gone(void) { NOTIFYICONDATAW d = notice_data(); Shell_NotifyIconW(NIM_DELETE, &d); }
static HICON app_icon(void) { HICON i = LoadIconW(GetModuleHandleW(NULL), MAKEINTRESOURCEW(1)); return i ? i : LoadIconW(NULL, (LPCWSTR)IDI_APPLICATION); }

typedef struct { char title[256], body[1024], thread[64]; } Notice;
static void notice_show(void *arg) {
    Notice *t = arg;
    if (!g_notice_msg) g_notice_msg = WM_APP + 1;
    NOTIFYICONDATAW d = notice_data();
    d.uFlags = NIF_ICON | NIF_MESSAGE | NIF_INFO | NIF_TIP;
    d.uCallbackMessage = g_notice_msg;
    d.hIcon = app_icon();
    wcscpy(d.szTip, L"Diri");
    wchar_t *title = win_wide(t->title), *body = win_wide(t->body[0] ? t->body : " ");
    wcsncpy(d.szInfoTitle, title, 63);
    wcsncpy(d.szInfo, body, 255);
    d.dwInfoFlags = NIIF_USER | NIIF_NOSOUND;
    free(title);
    free(body);
    snprintf(g_notice_thread, sizeof g_notice_thread, "%s", t->thread);
    if (!Shell_NotifyIconW(NIM_ADD, &d)) Shell_NotifyIconW(NIM_MODIFY, &d);
    free(t);
}
static void nothing(void *ctx) { (void)ctx; }
void win_notify(const char *title, const char *body, const char *thread_id) {
    Notice *t = calloc(1, sizeof *t);
    snprintf(t->title, sizeof t->title, "%s", title ? title : "");
    snprintf(t->body, sizeof t->body, "%s", body ? body : "");
    snprintf(t->thread, sizeof t->thread, "%s", thread_id ? thread_id : "");
    if (plat_is_main_thread()) notice_show(t);
    else diri_os_dispatch_async_bg(nothing, notice_show, t);
}

// ── Keys ─────────────────────────────────────────────────────────────────────

static int32_t key_from_vk(WPARAM vk, uint32_t ch) {
    switch (vk) {
    case VK_ESCAPE: return DIRI_KEY_ESCAPE;
    case VK_RETURN: return DIRI_KEY_ENTER;
    case VK_TAB: return DIRI_KEY_TAB;
    case VK_BACK: return DIRI_KEY_BACKSPACE;
    case VK_DELETE: return DIRI_KEY_DELETE;
    case VK_LEFT: return DIRI_KEY_LEFT;
    case VK_RIGHT: return DIRI_KEY_RIGHT;
    case VK_UP: return DIRI_KEY_UP;
    case VK_DOWN: return DIRI_KEY_DOWN;
    case VK_HOME: return DIRI_KEY_HOME;
    case VK_END: return DIRI_KEY_END;
    case VK_PRIOR: return DIRI_KEY_PAGE_UP;
    case VK_NEXT: return DIRI_KEY_PAGE_DOWN;
    case VK_SPACE: return DIRI_KEY_SPACE;
    case VK_ADD: return DIRI_KEY_EQUAL;
    case VK_SUBTRACT: return DIRI_KEY_MINUS;
    case 'A': return DIRI_KEY_A;
    case 'B': return DIRI_KEY_B;
    case 'C': return DIRI_KEY_C;
    case 'D': return DIRI_KEY_D;
    case 'J': return DIRI_KEY_J;
    case 'K': return DIRI_KEY_K;
    case 'L': return DIRI_KEY_L;
    case 'N': return DIRI_KEY_N;
    case 'P': return DIRI_KEY_P;
    case 'R': return DIRI_KEY_R;
    case 'S': return DIRI_KEY_S;
    case 'F': return DIRI_KEY_F;
    case 'G': return DIRI_KEY_G;
    case 'T': return DIRI_KEY_T;
    case 'V': return DIRI_KEY_V;
    case 'W': return DIRI_KEY_W;
    case 'X': return DIRI_KEY_X;
    case 'Z': return DIRI_KEY_Z;
    case '0': return DIRI_KEY_0;
    }
    if (vk >= '1' && vk <= '9') return DIRI_KEY_1 + (int32_t)(vk - '1');
    switch (ch) {
    case ',': return DIRI_KEY_COMMA;
    case '.': return DIRI_KEY_PERIOD;
    case '/': return DIRI_KEY_SLASH;
    case '\\': return DIRI_KEY_BACKSLASH;
    case '[': return DIRI_KEY_LBRACKET;
    case ']': return DIRI_KEY_RBRACKET;
    case '=': return DIRI_KEY_EQUAL;
    case '-': return DIRI_KEY_MINUS;
    }
    return DIRI_KEY_UNKNOWN;
}

static bool down(int vk) { return GetKeyState(vk) < 0; }
static uint32_t mods_now(void) { return (down(VK_SHIFT) ? 1u : 0) | (down(VK_CONTROL) ? 2u : 0) | (down(VK_MENU) ? 4u : 0); }

static bool g_shortcut_down[256]; // went down with Ctrl: only these send their release

static void shortcuts_released(void) { // the window lost the keyboard: their releases go elsewhere
    for (int vk = 0; vk < 256; vk++) {
        if (!g_shortcut_down[vk]) continue;
        g_shortcut_down[vk] = false;
        uint32_t ch = vk >= 'A' && vk <= 'Z' ? (uint32_t)vk + 32 : vk >= '0' && vk <= '9' ? (uint32_t)vk : MapVirtualKeyW((UINT)vk, MAPVK_VK_TO_CHAR) & 0x7FFF;
        DiriEvent *e = plat_event(DIRI_EV_KEY_UP);
        e->key = key_from_vk((WPARAM)vk, ch);
        e->mods = 0;
    }
}

// Windows types AltGr characters with Ctrl+Alt down: the right Alt of many layouts holds both, and
// Left Ctrl+Left Alt types them too (keyboards without AltGr, remote desktop). Whether this key
// types something with them is the layout's to say; one that types nothing is a shortcut.
// Flag 4 leaves the keyboard's state alone (Windows 10 1607 on), so a pending dead key still
// combines with the key after it; TranslateMessage has already made this key's WM_CHAR.
static bool ctrl_alt_types(WPARAM vk, LPARAM lp) {
    BYTE state[256];
    if (!GetKeyboardState(state)) return false;
    wchar_t out[8];
    int n = ToUnicodeEx((UINT)vk, (UINT)(lp >> 16) & 0xFF, state, out, 8, 0x4, GetKeyboardLayout(0));
    if (n < 0) return true; // a dead key: its accent goes on the next character
    for (int i = 0; i < n && i < 8; i++) if (out[i] >= 0x20 && out[i] != 0x7F) return true;
    return false;
}

static bool key_down(WPARAM vk, LPARAM lp, bool repeat) { // false: its character comes as text
    uint32_t ch = vk >= 'A' && vk <= 'Z' ? (uint32_t)vk + 32 : vk >= '0' && vk <= '9' ? (uint32_t)vk : MapVirtualKeyW((UINT)vk, MAPVK_VK_TO_CHAR) & 0x7FFF;
    int32_t key = key_from_vk(vk, ch);
    uint32_t mods = mods_now();
    bool control = (key >= DIRI_KEY_ESCAPE && key <= DIRI_KEY_END) || key == DIRI_KEY_PAGE_UP || key == DIRI_KEY_PAGE_DOWN;
    if (!control && ((mods & 6) == 0 || ((mods & 6) == 6 && ctrl_alt_types(vk, lp)))) return false;
    if (vk == VK_CONTROL || vk == VK_MENU || vk == VK_SHIFT) return true;
    DiriEvent *e = plat_event(DIRI_EV_KEY_DOWN);
    e->key = key;
    e->mods = mods;
    e->phase = DIRI_KEY_PHASE_HELD | (repeat ? DIRI_KEY_PHASE_REPEAT : 0);
    if (mods & 2) g_shortcut_down[vk & 0xFF] = true;
    if (!control && ch >= 0x20 && ch < 0x7F) { e->text[0] = (char)ch; e->text_len = 1; }
    return true;
}

static void type_char(wchar_t c) {
    static wchar_t high;
    wchar_t w[2] = {c, 0};
    int n = 1;
    if (c >= 0xD800 && c < 0xDC00) { high = c; return; }
    if (c >= 0xDC00 && c < 0xE000) { if (!high) return; w[0] = high; w[1] = c; n = 2; }
    high = 0;
    if (n == 1 && (c < 0x20 || c == 0x7F)) return;
    char out[8];
    plat_text_event(out, WideCharToMultiByte(CP_UTF8, 0, w, n, out, sizeof out, NULL, NULL));
}

static void ime_text(LPARAM what) {
    HIMC imc = ImmGetContext(g_hwnd);
    if (!imc) return;
    if (what & GCS_RESULTSTR) {
        wchar_t w[512];
        LONG n = ImmGetCompositionStringW(imc, GCS_RESULTSTR, w, sizeof w);
        char s[2048];
        if (n > 0) plat_text_event(s, WideCharToMultiByte(CP_UTF8, 0, w, n / 2, s, sizeof s, NULL, NULL));
    }
    if (what & GCS_COMPSTR) {
        wchar_t w[256];
        LONG n = ImmGetCompositionStringW(imc, GCS_COMPSTR, w, sizeof w);
        DiriEvent *e = plat_event(DIRI_EV_IME_MARKED);
        memset(e->text, 0, sizeof e->text);
        int at = 0;
        char s[1024];
        int len = n > 0 ? WideCharToMultiByte(CP_UTF8, 0, w, n / 2, s, sizeof s, NULL, NULL) : 0;
        at = len > 63 ? 63 : len;
        while (at < len && at > 0 && ((uint8_t)s[at] & 0xC0) == 0x80) at--;
        memcpy(e->text, s, (size_t)at);
        e->text_len = at;
    }
    ImmReleaseContext(g_hwnd, imc);
}
static void ime_end(void) {
    DiriEvent *e = plat_event(DIRI_EV_IME_MARKED);
    memset(e->text, 0, sizeof e->text);
    e->text_len = 0;
}
static void ime_spot(void) { // the candidates open under the caret
    static RECT last;
    const float *r = plat_ime_rect();
    float s = diri_os_pixel_scale();
    RECT c = {(LONG)(r[0] * s), (LONG)(r[1] * s), (LONG)((r[0] + r[2]) * s), (LONG)((r[1] + r[3]) * s)};
    if (memcmp(&c, &last, sizeof c) == 0) return;
    last = c;
    HIMC imc = ImmGetContext(g_hwnd);
    if (!imc) return;
    CANDIDATEFORM f = {.dwStyle = CFS_EXCLUDE, .ptCurrentPos = {c.left, c.bottom}, .rcArea = c};
    ImmSetCandidateWindow(imc, &f);
    COMPOSITIONFORM cf = {.dwStyle = CFS_POINT, .ptCurrentPos = {c.left, c.top}};
    ImmSetCompositionWindow(imc, &cf);
    ImmReleaseContext(g_hwnd, imc);
}

// ── The window ───────────────────────────────────────────────────────────────

static int frame_px(void) { // the resize border, which is outside what one sees
    UINT dpi = (UINT)lroundf(g_device_scale * 96);
    return GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}
static void client_size(int32_t *w, int32_t *h) { RECT r = {0}; GetClientRect(g_hwnd, &r); *w = r.right; *h = r.bottom; }
static double g_slot_since; // win_run: waiting for the swap chain's slot; cleared whenever a frame is drawn
static bool g_showing;          // win_run's ShowWindow
static int32_t g_drawn_w, g_drawn_h; // the client size draw_now last drew
static void draw_now(void) {
    int32_t w, h;
    client_size(&w, &h);
    if (g_showing && w == g_drawn_w && h == g_drawn_h) return;
    if (g_open && !IsIconic(g_hwnd)) { g_slot_since = 0; g_drawn_w = w; g_drawn_h = h; plat_render(w, h); }
}
static void dark_frame(void) {
    static int last = -1;
    BOOL d = plat_dark();
    if (last == d) return;
    last = d;
    DwmSetWindowAttribute(g_hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &d, sizeof d);
    COLORREF edge = d ? RGB(46, 46, 49) : RGB(208, 208, 212); // Windows 11; before that the system picks
    DwmSetWindowAttribute(g_hwnd, 34 /* DWMWA_BORDER_COLOR */, &edge, sizeof edge);
}

static bool g_press_drag, g_left_down, g_ctrl_alt_consumed; // g_left_down: press without release; g_ctrl_alt_consumed: key_down took a Ctrl+Alt chord
static POINT g_press, g_mid;

static void mouse_at(int32_t kind, LPARAM lp, int32_t key) {
    float s = diri_os_pixel_scale();
    DiriEvent *e = plat_event(kind);
    e->x = (float)GET_X_LPARAM(lp) / s;
    e->y = (float)GET_Y_LPARAM(lp) / s;
    e->mods = mods_now();
    e->key = key;
}
static void left_released(void) { // the release went elsewhere (Alt+Tab mid-drag): end the press here
    if (!g_left_down) return;
    g_left_down = false;
    POINT p = {0};
    GetCursorPos(&p);
    ScreenToClient(g_hwnd, &p);
    mouse_at(DIRI_EV_MOUSE_UP, MAKELPARAM((WORD)(SHORT)p.x, (WORD)(SHORT)p.y), 0);
}
static void mouse_away(void) { DiriEvent *e = plat_event(DIRI_EV_MOUSE_MOVE); e->x = e->y = -1000; e->mods = 0; e->key = 0; }

static LRESULT hit_test(LPARAM lp) {
    LRESULT r = DefWindowProcW(g_hwnd, WM_NCHITTEST, 0, lp);
    if (r != HTCLIENT && r != HTCAPTION && r != HTSYSMENU && r != HTMINBUTTON && r != HTMAXBUTTON && r != HTCLOSE) return r; // the borders Windows still has
    POINT p = {GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
    ScreenToClient(g_hwnd, &p);
    int32_t w, h;
    client_size(&w, &h);
    float s = diri_os_pixel_scale();
    int32_t cap = plat_caption_at((float)p.x / s, (float)p.y / s);
    if (!g_maximized && !g_fullscreen && p.y < (cap ? (int)lroundf(3 * g_device_scale) : frame_px())) return HTTOP; // the top border is ours: the app's strip covers it
    return cap == 1 ? HTMINBUTTON : cap == 2 ? HTMAXBUTTON : cap == 3 ? HTCLOSE : HTCLIENT;
}
static int32_t cap_of(WPARAM hit) { return hit == HTMINBUTTON ? 1 : hit == HTMAXBUTTON ? 2 : hit == HTCLOSE ? 3 : 0; }

static void save_frame(void) {
    WINDOWPLACEMENT p = {.length = sizeof p};
    if (g_fullscreen || !GetWindowPlacement(g_hwnd, &p)) return;
    RECT r = p.rcNormalPosition; // measured from the work area, as it is set
    float s = g_device_scale;
    plat_save_frame((DiriScreenRect){(float)r.left / s, (float)r.top / s, (float)(r.right - r.left) / s, (float)(r.bottom - r.top) / s}, p.showCmd == SW_SHOWMAXIMIZED || (p.showCmd == SW_SHOWMINIMIZED && (p.flags & WPF_RESTORETOMAXIMIZED)), false);
}

static void modal_tick(void) { // while Windows runs its own loop: moving, resizing, a dialog
    if (plat_tick(NULL) && gfx_slot_ready()) { draw_now(); dark_frame(); } // not ready: the next tick draws
}

// The refresh rate of the screen the window is on: animations at that rate are paced by the swap
// chain, slower ones by the loop's timer.
static void read_refresh(bool any_monitor) {
    static HMONITOR last;
    HMONITOR mon = MonitorFromWindow(g_hwnd, MONITOR_DEFAULTTONEAREST);
    if (!any_monitor && mon == last) return;
    last = mon;
    int32_t hz = 0;
    MONITORINFOEXW i = {.cbSize = sizeof i};
    DEVMODEW d = {.dmSize = sizeof d};
    if (GetMonitorInfoW(mon, (MONITORINFO *)&i) && EnumDisplaySettingsW(i.szDevice, ENUM_CURRENT_SETTINGS, &d) && d.dmDisplayFrequency > 1) hz = (int32_t)d.dmDisplayFrequency;
    DWM_TIMING_INFO t = {.cbSize = sizeof t};
    if (!hz && SUCCEEDED(DwmGetCompositionTimingInfo(NULL, &t)) && t.rateRefresh.uiDenominator) hz = (int32_t)lround((double)t.rateRefresh.uiNumerator / t.rateRefresh.uiDenominator);
    g_plat_display_hz = hz >= 24 && hz <= 1000 ? hz : 60;
}
static void seen_again(void) { g_gfx_min_frame_ms = 0; diri_os_request_render(); } // the next Present says whether it is still covered

static LRESULT CALLBACK handle(HWND hwnd, UINT m, WPARAM wp, LPARAM lp);

// Posted input carries when it happened (GetMessageTime, GetTickCount's clock); the rest is now.
static LRESULT CALLBACK proc(HWND hwnd, UINT m, WPARAM wp, LPARAM lp) {
    double was = g_plat_event_s;
    bool input = (m >= WM_MOUSEFIRST && m <= WM_MOUSELAST) || (m >= WM_KEYFIRST && m <= WM_KEYLAST);
    DWORD age = input ? GetTickCount() - (DWORD)GetMessageTime() : 0;
    g_plat_event_s = input ? (plat_now_ms() - (age < 10000 ? age : 0)) / 1000.0 : 0;
    LRESULT r = handle(hwnd, m, wp, lp);
    g_plat_event_s = was;
    return r;
}

static LRESULT CALLBACK handle(HWND hwnd, UINT m, WPARAM wp, LPARAM lp) {
    if (!g_hwnd) g_hwnd = hwnd;
    switch (m) {
    case WM_NCCALCSIZE: {
        if (!wp) break;
        NCCALCSIZE_PARAMS *c = (NCCALCSIZE_PARAMS *)lp;
        LONG top = c->rgrc[0].top;
        DefWindowProcW(hwnd, m, wp, lp);
        WINDOWPLACEMENT p = {.length = sizeof p};
        GetWindowPlacement(hwnd, &p);
        c->rgrc[0].top = top + (p.showCmd == SW_SHOWMAXIMIZED ? frame_px() : 0); // a maximized window hangs over the screen by its border
        return 0;
    }
    case WM_NCHITTEST: return hit_test(lp);
    case WM_NCPAINT: case WM_NCACTIVATE:
        if (m == WM_NCACTIVATE) return DefWindowProcW(hwnd, m, wp, -1); // no classic title bar flashes
        break;
    case WM_ERASEBKGND: return 1;
    case WM_PAINT: ValidateRect(hwnd, NULL); seen_again(); return 0;
    case WM_SIZE:
        g_maximized = wp == SIZE_MAXIMIZED;
        plat_set_shown(wp != SIZE_MINIMIZED);
        if (wp != SIZE_MINIMIZED) { g_gfx_min_frame_ms = 0; plat_event(DIRI_EV_RESIZE); draw_now(); }
        return 0;
    case WM_ACTIVATEAPP: if (wp) seen_again(); break;
    case WM_WINDOWPOSCHANGED: {
        const WINDOWPOS *w = (const WINDOWPOS *)lp;
        if (g_open && (w->flags & SWP_SHOWWINDOW || !(w->flags & SWP_NOZORDER)) && g_gfx_min_frame_ms > 0) seen_again(); // raised or shown: maybe uncovered
        if (g_open && !(w->flags & SWP_NOMOVE)) read_refresh(false); // on another screen
        break; // DefWindowProc sends WM_SIZE and WM_MOVE
    }
    case WM_DISPLAYCHANGE: read_refresh(true); break;
    case WM_GETMINMAXINFO: {
        MINMAXINFO *i = (MINMAXINFO *)lp;
        int f = frame_px();
        i->ptMinTrackSize.x = (LONG)lroundf(640 * g_device_scale) + f * 2;
        i->ptMinTrackSize.y = (LONG)lroundf(420 * g_device_scale) + f;
        return 0;
    }
    case WM_DPICHANGED: {
        const RECT *r = (const RECT *)lp;
        g_device_scale = (float)LOWORD(wp) / 96.0f;
        plat_set_scale(g_device_scale);
        SetWindowPos(hwnd, NULL, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
        read_refresh(true);
        diri_os_request_render();
        return 0;
    }
    case WM_ENTERSIZEMOVE: case WM_ENTERMENULOOP: SetTimer(hwnd, 1, 10, NULL); return 0;
    case WM_EXITSIZEMOVE: case WM_EXITMENULOOP: KillTimer(hwnd, 1); save_frame(); return 0;
    case WM_TIMER: modal_tick(); return 0;
    case WM_ENTERIDLE: modal_tick(); return 0;
    case WM_SETFOCUS: g_focused = true; g_gfx_min_frame_ms = 0; plat_set_key(true); return 0;
    case WM_KILLFOCUS: g_focused = false; g_press_drag = false; g_ctrl_alt_consumed = false; shortcuts_released(); left_released(); plat_set_key(false); return 0;
    case WM_CAPTURECHANGED: if ((HWND)lp != hwnd) left_released(); return 0; // taken by another window, or a system drag
    case WM_SETTINGCHANGE:
        if (lp && wcscmp((const wchar_t *)lp, L"ImmersiveColorSet") == 0) { read_dark(); diri_os_request_render(); }
        break;
    case WM_CLOSE: g_quit = true; win_wake(); return 0;
    case WM_QUERYENDSESSION: return TRUE;
    case WM_ENDSESSION: if (wp) { save_frame(); plat_will_quit(); } return 0;
    case WM_SETCURSOR:
        if (LOWORD(lp) == HTCLIENT) { SetCursor(cursor_now()); return TRUE; }
        break;

    case WM_NCMOUSEMOVE: {
        int32_t at = cap_of(wp);
        plat_caption_state(at, -1);
        if (!g_nc_tracking) {
            TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE | TME_NONCLIENT, hwnd, 0};
            g_nc_tracking = TrackMouseEvent(&t) != 0;
            mouse_away();
        }
        break;
    }
    case WM_NCMOUSELEAVE: g_nc_tracking = false; plat_caption_state(0, 0); break;
    case WM_NCLBUTTONDOWN: case WM_NCLBUTTONDBLCLK:
        if (cap_of(wp)) { plat_caption_state(cap_of(wp), cap_of(wp)); return 0; }
        break;
    case WM_NCLBUTTONUP: {
        int32_t at = cap_of(wp), was = plat_caption_pressed();
        plat_caption_state(-1, 0);
        if (at && at == was) {
            if (at == 1) ShowWindow(hwnd, SW_MINIMIZE);
            if (at == 2) ShowWindow(hwnd, g_maximized ? SW_RESTORE : SW_MAXIMIZE);
            if (at == 3) PostMessageW(hwnd, WM_CLOSE, 0, 0);
        }
        if (at) return 0;
        break;
    }

    case WM_LBUTTONDOWN: {
        float s = diri_os_pixel_scale();
        SetCapture(hwnd);
        int32_t clicks = plat_click_count((float)GET_X_LPARAM(lp) / s, (float)GET_Y_LPARAM(lp) / s, GetDoubleClickTime(), 5);
        mouse_at(DIRI_EV_MOUSE_DOWN, lp, clicks);
        g_left_down = true;
        plat_take_drag();
        draw_now(); // the app says in this frame whether the press was on its title bar
        g_press = (POINT){GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
        g_press_drag = plat_take_drag() && !g_fullscreen;
        if (g_press_drag && clicks == 2) { g_press_drag = false; g_left_down = false; ReleaseCapture(); ShowWindow(hwnd, g_maximized ? SW_RESTORE : SW_MAXIMIZE); }
        return 0;
    }
    case WM_LBUTTONUP: g_press_drag = false; g_left_down = false; mouse_at(DIRI_EV_MOUSE_UP, lp, 0); ReleaseCapture(); return 0;
    case WM_RBUTTONDOWN: mouse_at(DIRI_EV_RIGHT_MOUSE_DOWN, lp, 1); return 0;
    case WM_MBUTTONDOWN: g_mid = (POINT){GET_X_LPARAM(lp), GET_Y_LPARAM(lp)}; return 0;
    case WM_MBUTTONUP: {
        float slop = 6 * diri_os_pixel_scale();
        if (fabsf((float)(GET_X_LPARAM(lp) - g_mid.x)) <= slop && fabsf((float)(GET_Y_LPARAM(lp) - g_mid.y)) <= slop) mouse_at(DIRI_EV_MIDDLE_CLICK, lp, 1);
        return 0;
    }
    case WM_MOUSEMOVE:
        if (!g_tracking) { TRACKMOUSEEVENT t = {sizeof t, TME_LEAVE, hwnd, 0}; g_tracking = TrackMouseEvent(&t) != 0; plat_caption_state(0, -1); }
        if (g_press_drag && (wp & MK_LBUTTON) && (abs(GET_X_LPARAM(lp) - g_press.x) > 3 || abs(GET_Y_LPARAM(lp) - g_press.y) > 3)) {
            g_press_drag = false;
            g_left_down = false;
            mouse_at(DIRI_EV_MOUSE_UP, lp, 0); // Windows has the rest of this press
            POINT p;
            GetCursorPos(&p);
            ReleaseCapture();
            SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, MAKELPARAM(p.x, p.y));
            return 0;
        }
        mouse_at(DIRI_EV_MOUSE_MOVE, lp, 0);
        return 0;
    case WM_MOUSELEAVE: g_tracking = false; if (!(GetKeyState(VK_LBUTTON) < 0)) mouse_away(); return 0;
    case WM_MOUSEWHEEL: case WM_MOUSEHWHEEL: {
        POINT p = {GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
        ScreenToClient(hwnd, &p);
        UINT lines = 3;
        SystemParametersInfoW(SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
        if (lines > 20) lines = 20; // "one screen at a time"
        float by = (float)GET_WHEEL_DELTA_WPARAM(wp) / WHEEL_DELTA * (float)lines * 16.0f / plat_zoom(), s = diri_os_pixel_scale();
        DiriEvent *e = plat_event(DIRI_EV_SCROLL);
        e->x = (float)p.x / s;
        e->y = (float)p.y / s;
        if (m == WM_MOUSEHWHEEL) e->dx -= by;
        else if (down(VK_SHIFT)) e->dx += by;
        else e->dy += by;
        e->mods = mods_now();
        e->key = 0;
        return 0;
    }

    case WM_KEYDOWN: case WM_SYSKEYDOWN: {
        g_ctrl_alt_consumed = false;
        if (m == WM_SYSKEYDOWN && (wp == VK_SPACE || wp == VK_F4)) break; // the window menu, close
        if (wp == VK_PROCESSKEY || wp == VK_PACKET) return 0;
        bool consumed = key_down(wp, lp, (lp & (1 << 30)) != 0); // bit 30: the key was already down, so this is a repeat
        g_ctrl_alt_consumed = consumed && (mods_now() & 6) == 6;
        return 0;
    }
    case WM_KEYUP: case WM_SYSKEYUP: {
        if (wp == VK_CONTROL) {
            DiriEvent *e = plat_event(DIRI_EV_KEY_UP);
            e->key = DIRI_KEY_UNKNOWN;
            e->mods = mods_now() & ~2u;
            e->phase = DIRI_KEY_PHASE_MOD_RELEASE;
            break;
        }
        if (wp == VK_MENU || wp == VK_SHIFT || !g_shortcut_down[wp & 0xFF]) break;
        g_shortcut_down[wp & 0xFF] = false;
        uint32_t ch = wp >= 'A' && wp <= 'Z' ? (uint32_t)wp + 32 : wp >= '0' && wp <= '9' ? (uint32_t)wp : MapVirtualKeyW((UINT)wp, MAPVK_VK_TO_CHAR) & 0x7FFF;
        DiriEvent *e = plat_event(DIRI_EV_KEY_UP);
        e->key = key_from_vk(wp, ch);
        e->mods = mods_now();
        if (m == WM_SYSKEYUP) break; // Alt's release still goes on to Windows
        return 0;
    }
    case WM_CHAR: {
        bool block = down(VK_CONTROL) && (!down(VK_MENU) || g_ctrl_alt_consumed);
        g_ctrl_alt_consumed = false;
        g_text_repeat = (lp & (1L << 30)) != 0;
        if (!block) type_char((wchar_t)wp); // with Ctrl+Alt: an AltGr character not taken by key_down
        g_text_repeat = false;
        return 0;
    }
    case WM_SYSCHAR: if (wp == ' ') break; return 0;
    case WM_SYSCOMMAND: if ((wp & 0xFFF0) == SC_KEYMENU && lp == 0) return 0; break; // Alt alone opens nothing
    case WM_IME_SETCONTEXT: return DefWindowProcW(hwnd, m, wp, lp & ~(LPARAM)ISC_SHOWUICOMPOSITIONWINDOW);
    case WM_IME_STARTCOMPOSITION: return 0;
    case WM_IME_COMPOSITION: ime_text(lp); return 0;
    case WM_IME_ENDCOMPOSITION: ime_end(); return 0;
    case WM_APP + 1: // a notice
        if (LOWORD(lp) == NIN_BALLOONUSERCLICK) {
            if (g_notice_thread[0]) { DiriEvent *e = plat_event(DIRI_EV_NOTIFY_OPEN); e->text_len = (int32_t)snprintf(e->text, sizeof e->text, "%s", g_notice_thread); }
            if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
            SetForegroundWindow(hwnd);
        }
        if (LOWORD(lp) == NIN_BALLOONUSERCLICK || LOWORD(lp) == NIN_BALLOONTIMEOUT) notice_gone();
        return 0;
    }
    return DefWindowProcW(hwnd, m, wp, lp);
}

static BOOL CALLBACK screen_add(HMONITOR mon, HDC dc, RECT *r, LPARAM arg) {
    (void)dc; (void)r;
    struct { DiriScreenRect s[8]; int32_t n; } *l = (void *)arg;
    MONITORINFO i = {.cbSize = sizeof i};
    if (l->n < 8 && GetMonitorInfoW(mon, &i)) {
        float s = g_device_scale;
        DiriScreenRect a = {(float)i.rcWork.left / s, (float)i.rcWork.top / s, (float)(i.rcWork.right - i.rcWork.left) / s, (float)(i.rcWork.bottom - i.rcWork.top) / s};
        if ((i.dwFlags & MONITORINFOF_PRIMARY) && l->n) { l->s[l->n++] = l->s[0]; l->s[0] = a; }
        else l->s[l->n++] = a;
    }
    return TRUE;
}

void win_run(const char *title, int32_t w, int32_t h) {
    g_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    HINSTANCE self = GetModuleHandleW(NULL);
    g_device_scale = (float)GetDpiForSystem() / 96.0f;
    WNDCLASSEXW c = {.cbSize = sizeof c, .style = CS_HREDRAW | CS_VREDRAW, .lpfnWndProc = proc, .hInstance = self, .hIcon = app_icon(), .hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW), .lpszClassName = L"DiriOdin"};
    RegisterClassExW(&c);

    struct { DiriScreenRect s[8]; int32_t n; } screens = {0};
    EnumDisplayMonitors(NULL, NULL, screen_add, (LPARAM)&screens);
    DiriScreenRect f = {-1, -1, (float)w, (float)h};
    bool zoomed = false, full = false, placed = plat_load_frame(&f, &zoomed, &full);
    if (!placed) { f.x = screens.s[0].x + (screens.s[0].w - f.w) / 2; f.y = screens.s[0].y + (screens.s[0].h - f.h) / 2; }
    f = diri_clamp_window_frame(f, screens.s, screens.n, 640, 420);

    wchar_t *t = win_wide(title);
    float s = g_device_scale;
    CreateWindowExW(0, L"DiriOdin", t, WS_OVERLAPPEDWINDOW, (int)lroundf(f.x * s), (int)lroundf(f.y * s), (int)lroundf(f.w * s), (int)lroundf(f.h * s), NULL, NULL, self, NULL);
    free(t);
    if (!g_hwnd) { fprintf(stderr, "diri: can't open a window\n"); exit(1); }
    g_device_scale = (float)GetDpiForWindow(g_hwnd) / 96.0f;
    plat_set_scale(g_device_scale);
    SetWindowPos(g_hwnd, NULL, 0, 0, 0, 0, SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE); // the strip becomes ours
    win_system_dark();
    if (zoomed) g_maximized = true;
    read_refresh(true);
    // The graphics device is made on its own thread since main (plat_d3d.cpp); the first frame is
    // laid out meanwhile, then the device is waited for.
    { int32_t cw, ch; client_size(&cw, &ch); plat_prelayout(cw, ch); }
    plat_gfx_start();
    if (!gfx_attach(&g_hwnd)) { fprintf(stderr, "diri: can't draw in the window\n"); exit(1); }
    g_open = true;
    draw_now(); // drawn before it is shown, so it never opens empty
    dark_frame();
    g_showing = true; // its WM_SIZE has the size just drawn: not drawn again (that waited a refresh)
    ShowWindow(g_hwnd, zoomed ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    SetForegroundWindow(g_hwnd);
    g_showing = false;

    // Sleeps end on time: a plain timeout is rounded up to the system's 15.6 ms tick, so a 33 ms
    // wait lasted 47 ms and a due frame sat a tick late. Without it (before Windows 10 1803) the
    // timeouts below are used as they are.
    HANDLE timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    double last = 0, save_at = 0;
    g_slot_since = 0;
    RECT seen = {0};
    while (!g_quit) {
        MSG msg;
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) { g_quit = true; break; }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if (g_quit) break;
        RECT at;
        GetWindowRect(g_hwnd, &at);
        if (memcmp(&at, &seen, sizeof at) != 0) { seen = at; save_at = plat_now_ms() + 600; }
        double wait = 0;
        bool promoted = gfx_promote();
        bool due = plat_tick(&wait) || promoted;
        double now = plat_now_ms();
        if (due && !promoted && now - last < g_gfx_min_frame_ms) { due = false; wait = g_gfx_min_frame_ms - (now - last); }
        // A frame is due, but the screen hasn't taken the last one: wait for its room with the
        // messages, not inside gfx_frame where typing and clicks would queue behind it.
        HANDLE slot = NULL;
        if (!due) g_slot_since = 0;
        else if (!gfx_slot_ready()) {
            if (!g_slot_since) g_slot_since = now;
            if (now - g_slot_since >= 100) gfx_slot_give_up(); // it never came (covered, a driver hiccup): draw as before
            else { slot = gfx_wait_handle(); due = slot == NULL; wait = 100 - (now - g_slot_since); }
        }
        if (due) {
            if (g_slot_since) g_plat_frame_wait_ms += now - g_slot_since;
            g_slot_since = 0;
            last = now;
            draw_now();
            dark_frame();
            ime_spot();
            continue;
        }
        if (!g_ole_ready && !slot) { ole_init(); continue; }
        if (save_at) {
            if (now >= save_at) { save_at = 0; save_frame(); }
            else if (wait < 0 || save_at - now < wait) wait = save_at - now;
        }
        HANDLE on[3] = {g_wake};
        DWORD count = 1;
        if (slot) on[count++] = slot;
        if (timer && wait > 0) {
            LONGLONG ticks = (LONGLONG)(wait * 10000.0); // relative, in 100 ns
            if (ticks < 1) ticks = 1;
            LARGE_INTEGER due_in = {.QuadPart = -ticks};
            if (SetWaitableTimerEx(timer, &due_in, 0, NULL, NULL, NULL, 0)) on[count++] = timer;
        }
        DWORD r = MsgWaitForMultipleObjectsEx(count, on, wait < 0 ? INFINITE : (DWORD)ceil(wait), QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (slot && r == WAIT_OBJECT_0 + 1) gfx_took_slot(); // the wait took the signal: it is this frame's
    }
    if (timer) CloseHandle(timer);
    save_frame();
    if (g_notice_msg) notice_gone();
    plat_will_quit();
    if (g_ole_ready) RevokeDragDrop(g_hwnd);
    DestroyWindow(g_hwnd);
    ExitProcess(0);
}

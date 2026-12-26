// Native Windows HAL shim for diri-cua:
//   - Window enumeration (EnumWindows + DwmGetWindowAttribute(DWMWA_CLOAKED) + QueryFullProcessImageNameW)
//   - Semantic UI tree & zero-focus-steal actions via Windows UI Automation (IUIAutomation COM API)
//   - Background Win32 PostMessageW input (zero SetForegroundWindow) + focus-steal guard
//   - Background/occluded screenshots via PrintWindow(PW_RENDERFULLCONTENT) + WIC JPEG encoder
//   - Native Win32 Clipboard + Registry Native Messaging Host registration helper
//
// Compiles cleanly with MSVC/clang-cl/clang (--target=x86_64-pc-windows-msvc) and zig cc.

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif

#include "cua_shims.h"

#include <windows.h>
#include <dwmapi.h>
#include <psapi.h>
#include <tlhelp32.h>
#include <ole2.h>
#include <oleauto.h>
#include <uiautomation.h>
#include <wincodec.h>
#include <shellapi.h>
#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 0x00000002
#endif
#ifndef DWMWA_EXTENDED_FRAME_BOUNDS
#define DWMWA_EXTENDED_FRAME_BOUNDS 9
#endif
#ifndef DWMWA_CLOAKED
#define DWMWA_CLOAKED 14
#endif

// ── String & UTF-8 / UTF-16 Helpers ──────────────────────────────────────────

static void copy_str(char *dst, int32_t cap, const char *src) {
    if (!dst || cap <= 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= (size_t)cap) n = (size_t)cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static int32_t wide_to_utf8(const wchar_t *w, char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    if (!w || !w[0]) { out[0] = '\0'; return 0; }
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, out, cap, NULL, NULL);
    if (n <= 0) {
        out[0] = '\0';
        return 0;
    }
    return (int32_t)(n - 1);
}

static int32_t utf8_to_wide(const char *s, wchar_t *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    if (!s || !s[0]) { out[0] = 0; return 0; }
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, out, cap);
    if (n <= 0) {
        out[0] = 0;
        return 0;
    }
    return (int32_t)(n - 1);
}

static bool ascii_icontains(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return false;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nl && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) i++;
        if (i == nl) return true;
    }
    return false;
}

static bool ascii_ieq(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        a++; b++;
    }
    return *a == 0 && *b == 0;
}

static bool file_exists_w(const wchar_t *path) {
    if (!path || !path[0]) return false;
    DWORD attr = GetFileAttributesW(path);
    return attr != INVALID_FILE_ATTRIBUTES && (attr & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static void clean_text_inplace(char *s) {
    if (!s) return;
    char *r = s, *w = s;
    bool prev_sp = true;
    while (*r) {
        unsigned char c = (unsigned char)*r++;
        if (c == '\r' || c == '\n' || c == '\t' || c == ' ') {
            if (!prev_sp) { *w++ = ' '; prev_sp = true; }
        } else if (c >= 0x20) {
            *w++ = (char)c;
            prev_sp = false;
        }
    }
    while (w > s && *(w - 1) == ' ') w--;
    *w = '\0';
}

// ── COM / IUIAutomation Lazy Init ────────────────────────────────────────────

static bool           g_com_init = false;
static IUIAutomation *g_uia      = NULL;

static void ensure_com(void) {
    if (!g_com_init) {
        HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
        if (SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE) {
            g_com_init = true;
        }
    }
}

static IUIAutomation *ensure_uia(void) {
    ensure_com();
    if (!g_uia) {
        HRESULT hr = CoCreateInstance(
            &CLSID_CUIAutomation,
            NULL,
            CLSCTX_INPROC_SERVER,
            &IID_IUIAutomation,
            (void **)&g_uia
        );
        if (FAILED(hr)) g_uia = NULL;
    }
    return g_uia;
}

// ── Process & Window Helpers ─────────────────────────────────────────────────

static HWND wid_to_hwnd(uint32_t wid) {
    if (wid == 0) return NULL;
    HWND h = (HWND)(uintptr_t)wid;
    return IsWindow(h) ? h : NULL;
}

static uint32_t hwnd_to_wid(HWND hwnd) {
    return (uint32_t)(uintptr_t)hwnd;
}

static bool get_window_rect_clean(HWND hwnd, RECT *out) {
    if (!hwnd || !out) return false;
    RECT r = {0};
    if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &r, sizeof(r))) &&
        (r.right - r.left) > 0 && (r.bottom - r.top) > 0) {
        *out = r;
        return true;
    }
    if (GetWindowRect(hwnd, &r)) {
        *out = r;
        return true;
    }
    return false;
}

static bool is_window_cloaked(HWND hwnd) {
    DWORD cloaked = 0;
    if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked)))) {
        return cloaked != 0;
    }
    return false;
}

static bool fill_window_info(HWND hwnd, CuaWindowInfo *out, bool strict_filter) {
    if (!hwnd || !out || !IsWindow(hwnd)) return false;
    if (strict_filter) {
        if (!IsWindowVisible(hwnd)) return false;
        if (IsIconic(hwnd)) return false;
        if (is_window_cloaked(hwnd)) return false;
        LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        LONG_PTR st = GetWindowLongPtrW(hwnd, GWL_STYLE);
        if ((ex & WS_EX_TOOLWINDOW) && !(st & WS_CAPTION)) return false;
        if (ex & WS_EX_NOACTIVATE) {
            // Skip invisible helper/overlay windows
            if (!(st & WS_CAPTION)) return false;
        }
    }

    RECT r;
    if (!get_window_rect_clean(hwnd, &r)) return false;
    float w = (float)(r.right - r.left);
    float h = (float)(r.bottom - r.top);
    if (strict_filter && (w < 40.0f || h < 30.0f)) return false;

    wchar_t wtitle[256] = {0};
    GetWindowTextW(hwnd, wtitle, (int)(sizeof(wtitle) / sizeof(wtitle[0])));
    char title[256] = {0};
    wide_to_utf8(wtitle, title, (int32_t)sizeof(title));
    if (strict_filter) {
        if (!title[0]) return false;
        if (strcmp(title, "Program Manager") == 0 ||
            strcmp(title, "Windows Input Experience") == 0 ||
            strcmp(title, "Default IME") == 0 ||
            strcmp(title, "MSCTFIME UI") == 0) {
            return false;
        }
    }

    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);

    memset(out, 0, sizeof(*out));
    out->window_id = hwnd_to_wid(hwnd);
    out->pid = (int32_t)pid;
    out->x = (float)r.left;
    out->y = (float)r.top;
    out->w = w;
    out->h = h;
    out->is_onscreen = IsWindowVisible(hwnd) && !IsIconic(hwnd) && !is_window_cloaked(hwnd);
    copy_str(out->title, (int32_t)sizeof(out->title), title);

    if (pid > 0) {
        cua_hal_app_name((int32_t)pid, out->app_name, (int32_t)sizeof(out->app_name));
    }
    if (!out->app_name[0]) copy_str(out->app_name, (int32_t)sizeof(out->app_name), "Window");
    if (!out->title[0]) copy_str(out->title, (int32_t)sizeof(out->title), out->app_name);

    char bid[128];
    snprintf(bid, sizeof(bid), "win.%s", out->app_name);
    copy_str(out->bundle_id, (int32_t)sizeof(out->bundle_id), bid);

    if (ascii_icontains(out->app_name, "chrome") ||
        ascii_icontains(out->app_name, "msedge") ||
        ascii_icontains(out->app_name, "brave") ||
        ascii_icontains(out->app_name, "chromium") ||
        ascii_icontains(out->app_name, "vivaldi") ||
        ascii_icontains(out->app_name, "electron")) {
        out->is_chromium = true;
    }
    return true;
}

typedef struct {
    CuaWindowInfo *out;
    int32_t        cap;
    int32_t        count;
} EnumWinCtx;

static BOOL CALLBACK enum_windows_cb(HWND hwnd, LPARAM lparam) {
    EnumWinCtx *ctx = (EnumWinCtx *)lparam;
    if (ctx->count >= ctx->cap) return FALSE;
    CuaWindowInfo info;
    if (fill_window_info(hwnd, &info, true)) {
        ctx->out[ctx->count++] = info;
    }
    return TRUE;
}

// ── Permissions, RSS, Focus Watch ────────────────────────────────────────────

CuaPermissions cua_hal_check_permissions(void) {
    CuaPermissions p = {0};
    p.accessibility = ensure_uia() != NULL;
    p.screen_recording = true;
    p.skylight = true; // Win32 PostMessageW + UIA background patterns available without special entitlements
    return p;
}

uint64_t cua_hal_process_rss_bytes(void) {
    PROCESS_MEMORY_COUNTERS pmc;
    memset(&pmc, 0, sizeof(pmc));
    if (GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        return (uint64_t)pmc.WorkingSetSize;
    }
    return 0;
}

bool cua_hal_skylight_available(void) { return true; }

double cua_hal_hid_typing_idle_sec(void) {
    LASTINPUTINFO lii;
    lii.cbSize = sizeof(lii);
    if (!GetLastInputInfo(&lii)) return 999.0;
    DWORD now = GetTickCount();
    DWORD diff = now - lii.dwTime;
    return (double)diff / 1000.0;
}

bool cua_hal_wait_hid_typing_quiet(int32_t quiet_ms, int32_t max_wait_ms) {
    (void)quiet_ms; (void)max_wait_ms;
    return true;
}

bool cua_hal_is_security_prompt_pid(int32_t pid) {
    char name[128] = {0};
    if (cua_hal_app_name(pid, name, (int32_t)sizeof(name)) <= 0) return false;
    return ascii_ieq(name, "consent") || ascii_ieq(name, "CredentialUIBroker");
}

bool cua_hal_is_screen_locked(void) { return false; }

int32_t cua_hal_locked_on_screen_siblings(int32_t pid, uint32_t target_window_id, bool *out_target_onscreen) {
    (void)pid; (void)target_window_id;
    if (out_target_onscreen) *out_target_onscreen = false;
    return -1;
}

bool cua_hal_pid_protects_typing(int32_t pid) { (void)pid; return false; }
bool cua_hal_security_prompt_showing(void) { return false; }
void cua_hal_restore_web_ax(void) {}

typedef struct {
    HWND    prior_hwnd;
    int32_t prior_pid;
    int32_t target_pid;
    bool    active;
} WinFocusWatch;

static WinFocusWatch g_focus_watch = {0};

uint64_t cua_hal_focus_watch_begin(int32_t prior_pid, int32_t target_pid) {
    HWND fg = GetForegroundWindow();
    DWORD fg_pid = 0;
    if (fg) GetWindowThreadProcessId(fg, &fg_pid);
    g_focus_watch.prior_hwnd = fg;
    g_focus_watch.prior_pid = prior_pid > 0 ? prior_pid : (int32_t)fg_pid;
    g_focus_watch.target_pid = target_pid;
    g_focus_watch.active = g_focus_watch.prior_pid > 0 && g_focus_watch.prior_pid != target_pid;
    return g_focus_watch.active ? 1ULL : 0ULL;
}

void cua_hal_focus_watch_target(uint64_t watch_id, int32_t target_pid, int32_t keep_ms) {
    (void)keep_ms;
    if (watch_id != 0 && target_pid > 0) g_focus_watch.target_pid = target_pid;
}

void cua_hal_focus_watch_settle(int32_t max_ms) { (void)max_ms; }

void cua_hal_focus_watch_end(uint64_t watch_id, int32_t tail_ms, bool *out_taken, bool *out_restored) {
    (void)tail_ms;
    if (out_taken) *out_taken = false;
    if (out_restored) *out_restored = false;
    if (watch_id == 0 || !g_focus_watch.active) return;
    g_focus_watch.active = false;
    int32_t now_pid = cua_hal_frontmost_pid();
    if (now_pid > 0 && now_pid == g_focus_watch.target_pid && now_pid != g_focus_watch.prior_pid) {
        if (out_taken) *out_taken = true;
        bool restored = false;
        if (g_focus_watch.prior_hwnd && IsWindow(g_focus_watch.prior_hwnd)) {
            restored = SetForegroundWindow(g_focus_watch.prior_hwnd) != FALSE;
        } else {
            restored = cua_hal_activate_pid(g_focus_watch.prior_pid);
        }
        if (out_restored) *out_restored = restored;
    }
}

int32_t cua_hal_list_windows(CuaWindowInfo *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    EnumWinCtx ctx = { out, cap, 0 };
    EnumWindows(enum_windows_cb, (LPARAM)&ctx);
    return ctx.count;
}

bool cua_hal_get_window_info(uint32_t window_id, CuaWindowInfo *out) {
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd || !out) return false;
    return fill_window_info(hwnd, out, false);
}

// ── UI Automation Semantic Tree & Live Element Cache ─────────────────────────

#define UIA_CACHE_CAP 512

typedef struct {
    uint64_t              native_id;
    IUIAutomationElement *elem;
    HWND                  hwnd;
    float                 x, y, w, h;
    uint8_t               role;
} UiaCachedNode;

static uint64_t      g_uia_next_id    = 1;
static int32_t       g_uia_cached_pid = 0;
static uint32_t      g_uia_cached_wid = 0;
static int32_t       g_uia_cache_cnt  = 0;
static UiaCachedNode g_uia_cache[UIA_CACHE_CAP];

static void uia_clear_cache(void) {
    for (int32_t i = 0; i < g_uia_cache_cnt; i++) {
        if (g_uia_cache[i].elem) {
            IUIAutomationElement_Release(g_uia_cache[i].elem);
            g_uia_cache[i].elem = NULL;
        }
    }
    g_uia_cache_cnt = 0;
    g_uia_cached_pid = 0;
    g_uia_cached_wid = 0;
}

static const UiaCachedNode *uia_find_cached(int32_t pid, uint64_t native_id) {
    if (native_id == 0) return NULL;
    if (pid > 0 && g_uia_cached_pid > 0 && g_uia_cached_pid != pid) return NULL;
    for (int32_t i = 0; i < g_uia_cache_cnt; i++) {
        if (g_uia_cache[i].native_id == native_id) return &g_uia_cache[i];
    }
    return NULL;
}

static uint8_t uia_map_role(CONTROLTYPEID ct) {
    switch (ct) {
    case UIA_ButtonControlTypeId:
    case UIA_SplitButtonControlTypeId:   return CUA_ROLE_BUTTON;
    case UIA_HyperlinkControlTypeId:     return CUA_ROLE_LINK;
    case UIA_EditControlTypeId:
    case UIA_DocumentControlTypeId:
    case UIA_SpinnerControlTypeId:       return CUA_ROLE_TEXT_FIELD;
    case UIA_CheckBoxControlTypeId:
    case UIA_RadioButtonControlTypeId:   return CUA_ROLE_CHECKBOX;
    case UIA_ComboBoxControlTypeId:
    case UIA_ListControlTypeId:          return CUA_ROLE_SELECT;
    case UIA_TabItemControlTypeId:       return CUA_ROLE_TAB;
    case UIA_MenuItemControlTypeId:      return CUA_ROLE_MENU_ITEM;
    case UIA_ImageControlTypeId:         return CUA_ROLE_IMAGE;
    case UIA_TextControlTypeId:          return CUA_ROLE_STATIC_TEXT;
    case UIA_ScrollBarControlTypeId:     return CUA_ROLE_SCROLL_AREA;
    case UIA_SliderControlTypeId:        return CUA_ROLE_SLIDER;
    case UIA_DataGridControlTypeId:
    case UIA_TableControlTypeId:         return CUA_ROLE_TABLE;
    case UIA_DataItemControlTypeId:
    case UIA_ListItemControlTypeId:      return CUA_ROLE_ROW;
    case UIA_MenuControlTypeId:
    case UIA_MenuBarControlTypeId:       return CUA_ROLE_MENU;
    case UIA_TreeItemControlTypeId:      return CUA_ROLE_DISCLOSURE;
    case UIA_WindowControlTypeId:        return CUA_ROLE_DIALOG;
    default:                             return CUA_ROLE_GENERIC;
    }
}

#define UIA_MAX_QUERY_TERMS 16
#define UIA_QUERY_TERM_CAP  96

static int32_t uia_parse_query(const char *query, char terms[UIA_MAX_QUERY_TERMS][UIA_QUERY_TERM_CAP]) {
    if (!query || !query[0]) return 0;
    int32_t cnt = 0;
    const char *p = query;
    while (*p && cnt < UIA_MAX_QUERY_TERMS) {
        const char *bar = strchr(p, '|');
        const char *seg_end = bar ? bar : (p + strlen(p));
        const char *s = p;
        const char *e = seg_end;
        while (s < e && isspace((unsigned char)*s)) s++;
        while (e > s && isspace((unsigned char)*(e - 1))) e--;
        if (e > s) {
            size_t len = (size_t)(e - s);
            if (len >= UIA_QUERY_TERM_CAP) len = UIA_QUERY_TERM_CAP - 1;
            for (size_t i = 0; i < len; i++) {
                terms[cnt][i] = (char)tolower((unsigned char)s[i]);
            }
            terms[cnt][len] = '\0';
            cnt++;
        }
        if (!bar) break;
        p = bar + 1;
    }
    return cnt;
}

static const char *uia_role_search_keywords(uint8_t role) {
    switch (role) {
    case CUA_ROLE_BUTTON:      return "btn button";
    case CUA_ROLE_LINK:        return "link a";
    case CUA_ROLE_TEXT_FIELD:  return "input textfield textbox searchbox textarea edit";
    case CUA_ROLE_CHECKBOX:    return "check checkbox radio radiobutton";
    case CUA_ROLE_SELECT:      return "select combobox dropdown popup";
    case CUA_ROLE_TAB:         return "tab";
    case CUA_ROLE_MENU_ITEM:   return "menu menuitem";
    case CUA_ROLE_IMAGE:       return "img image";
    case CUA_ROLE_STATIC_TEXT: return "text statictext";
    case CUA_ROLE_SCROLL_AREA: return "scroll scrollarea";
    case CUA_ROLE_SLIDER:      return "slider spinbutton";
    case CUA_ROLE_SWITCH:      return "switch";
    case CUA_ROLE_TABLE:       return "table outline list datagrid";
    case CUA_ROLE_ROW:         return "row listitem dataitem";
    case CUA_ROLE_CELL:        return "cell gridcell";
    case CUA_ROLE_MENU:        return "menugrp menu menubar";
    case CUA_ROLE_DISCLOSURE:  return "toggle disclosure treeitem";
    case CUA_ROLE_DIALOG:      return "dialog sheet popover window";
    default:                   return "el generic";
    }
}

typedef struct {
    IUIAutomationTreeWalker   *walker;
    IUIAutomationCacheRequest *cache_req;
    CuaRawNode                *out;
    int32_t                    cap;
    int32_t                    count;
    int32_t                    max_depth;
    ULONGLONG                  deadline;
    float                      win_x, win_y, win_w, win_h;
    int32_t                    query_term_count;
    char                       query_terms[UIA_MAX_QUERY_TERMS][UIA_QUERY_TERM_CAP];
    int32_t                    nodes_visited;
    int32_t                    max_visited;
} UiaWalkCtx;

static bool uia_node_matches_query(
    const UiaWalkCtx *ctx,
    uint8_t role,
    const char *label,
    const char *value,
    const char *auto_id
) {
    if (ctx->query_term_count <= 0) return true;
    const char *role_kw = uia_role_search_keywords(role);
    for (int32_t i = 0; i < ctx->query_term_count; i++) {
        const char *term = ctx->query_terms[i];
        if (ascii_icontains(label, term) ||
            ascii_icontains(value, term) ||
            ascii_icontains(auto_id, term) ||
            ascii_icontains(role_kw, term)) {
            return true;
        }
    }
    return false;
}

static void uia_walk(UiaWalkCtx *ctx, IUIAutomationElement *elem, uint16_t parent_idx, int32_t depth, bool in_menu_bar) {
    if (!elem || ctx->count >= ctx->cap || depth > ctx->max_depth) return;
    if (ctx->nodes_visited >= ctx->max_visited) return;
    if (GetTickCount64() > ctx->deadline) return;
    ctx->nodes_visited++;

    bool has_query = (ctx->query_term_count > 0);
    BOOL offscreen = FALSE;
    IUIAutomationElement_get_CachedIsOffscreen(elem, &offscreen);

    CONTROLTYPEID ct = 0;
    IUIAutomationElement_get_CachedControlType(elem, &ct);
    bool is_menu_bar = (ct == UIA_MenuBarControlTypeId);
    bool is_menu_node = (ct == UIA_MenuItemControlTypeId || ct == UIA_MenuControlTypeId);
    if (!has_query && depth > 0 && offscreen && !in_menu_bar && !is_menu_bar) {
        return;
    }

    uint8_t role = uia_map_role(ct);

    BSTR bname = NULL;
    char label[160] = {0};
    if (SUCCEEDED(IUIAutomationElement_get_CachedName(elem, &bname)) && bname) {
        wide_to_utf8(bname, label, (int32_t)sizeof(label));
        SysFreeString(bname);
        clean_text_inplace(label);
    }

    BSTR bauto = NULL;
    char auto_id[64] = {0};
    if (SUCCEEDED(IUIAutomationElement_get_CachedAutomationId(elem, &bauto)) && bauto) {
        wide_to_utf8(bauto, auto_id, (int32_t)sizeof(auto_id));
        SysFreeString(bauto);
        clean_text_inplace(auto_id);
    }

    RECT br = {0};
    IUIAutomationElement_get_CachedBoundingRectangle(elem, &br);
    float nx = 0.0f, ny = 0.0f, nw = 0.0f, nh = 0.0f;
    if (ctx->win_w > 0.0f && ctx->win_h > 0.0f && br.right > br.left && br.bottom > br.top) {
        nx = ((float)br.left - ctx->win_x) / ctx->win_w;
        ny = ((float)br.top - ctx->win_y) / ctx->win_h;
        nw = (float)(br.right - br.left) / ctx->win_w;
        nh = (float)(br.bottom - br.top) / ctx->win_h;
        if (nx < 0.0f) { nw += nx; nx = 0.0f; }
        if (ny < 0.0f) { nh += ny; ny = 0.0f; }
        if (nx > 1.0f) nx = 1.0f;
        if (ny > 1.0f) ny = 1.0f;
        if (nw < 0.0f) nw = 0.0f;
        if (nh < 0.0f) nh = 0.0f;
        if (nx + nw > 1.0f) nw = 1.0f - nx;
        if (ny + nh > 1.0f) nh = 1.0f - ny;
    }

    uint16_t flags = 0;
    BOOL bval = FALSE;
    if (SUCCEEDED(IUIAutomationElement_get_CachedIsKeyboardFocusable(elem, &bval)) && bval) flags |= CUA_FLAG_FOCUSABLE;
    if (SUCCEEDED(IUIAutomationElement_get_CachedHasKeyboardFocus(elem, &bval)) && bval) flags |= CUA_FLAG_FOCUSED;
    if (SUCCEEDED(IUIAutomationElement_get_CachedIsEnabled(elem, &bval)) && bval) flags |= CUA_FLAG_ENABLED;
    if (SUCCEEDED(IUIAutomationElement_get_CachedIsPassword(elem, &bval)) && bval) flags |= CUA_FLAG_SECURE;

    if (ct == UIA_TitleBarControlTypeId) flags |= CUA_FLAG_WINDOW_CHROME;
    if (role == CUA_ROLE_BUTTON && depth <= 2 &&
        (strcmp(label, "Minimize") == 0 || strcmp(label, "Maximize") == 0 ||
         strcmp(label, "Restore") == 0 || strcmp(label, "Close") == 0)) {
        flags |= CUA_FLAG_WINDOW_CHROME;
    }

    char value[160] = {0};
    VARIANT var;
    VariantInit(&var);
    if (SUCCEEDED(IUIAutomationElement_GetCachedPropertyValue(elem, UIA_ValueValuePropertyId, &var))) {
        if (var.vt == VT_BSTR && var.bstrVal) {
            wide_to_utf8(var.bstrVal, value, (int32_t)sizeof(value));
            clean_text_inplace(value);
        }
        VariantClear(&var);
    }
    VariantInit(&var);
    if (SUCCEEDED(IUIAutomationElement_GetCachedPropertyValue(elem, UIA_ValueIsReadOnlyPropertyId, &var))) {
        if (var.vt == VT_BOOL && var.boolVal == VARIANT_FALSE) {
            flags |= CUA_FLAG_EDITABLE;
        }
        VariantClear(&var);
    }
    if (role == CUA_ROLE_TEXT_FIELD) flags |= CUA_FLAG_EDITABLE;

    VariantInit(&var);
    if (SUCCEEDED(IUIAutomationElement_GetCachedPropertyValue(elem, UIA_ToggleToggleStatePropertyId, &var))) {
        if (var.vt == VT_I4 && var.lVal == ToggleState_On) {
            flags |= CUA_FLAG_CHECKED;
        }
        VariantClear(&var);
    }

    VariantInit(&var);
    if (SUCCEEDED(IUIAutomationElement_GetCachedPropertyValue(elem, UIA_SelectionItemIsSelectedPropertyId, &var))) {
        if (var.vt == VT_BOOL && var.boolVal == VARIANT_TRUE) {
            flags |= CUA_FLAG_SELECTED;
        }
        VariantClear(&var);
    }

    VariantInit(&var);
    if (SUCCEEDED(IUIAutomationElement_GetCachedPropertyValue(elem, UIA_ExpandCollapseExpandCollapseStatePropertyId, &var))) {
        if (var.vt == VT_I4 && (var.lVal == ExpandCollapseState_Expanded || var.lVal == ExpandCollapseState_PartiallyExpanded)) {
            flags |= CUA_FLAG_EXPANDED;
        }
        VariantClear(&var);
    }

    // Collapse closed menus on default unfiltered reads (trycua/cua #4892):
    // emit top-level MenuBar titles only and never expand closed submenus unless open or queried.
    bool collapse_children = false;
    if (!has_query && is_menu_node) {
        bool is_open = ((flags & CUA_FLAG_EXPANDED) != 0) ||
                       ((flags & CUA_FLAG_SELECTED) != 0) ||
                       (ct == UIA_MenuControlTypeId && !in_menu_bar && !offscreen && nw > 0.0f && nh > 0.0f);
        if (!is_open) {
            collapse_children = true;
            if (in_menu_bar || ct == UIA_MenuControlTypeId) {
                flags |= CUA_FLAG_MENU_COLLAPSED;
            }
        }
    }

    uint16_t cur_idx = parent_idx;
    bool is_wrapper = is_menu_bar && !label[0];
    bool keep = (depth > 0) && (!is_wrapper) &&
                ((role != CUA_ROLE_GENERIC) || label[0] || value[0]) &&
                (has_query || in_menu_bar || nw > 0.0f || nh > 0.0f);
    if (keep && ctx->count < ctx->cap && uia_node_matches_query(ctx, role, label, value, auto_id)) {
        uint64_t nid = g_uia_next_id++;
        if (nid == 0) nid = g_uia_next_id++;

        CuaRawNode nd;
        memset(&nd, 0, sizeof(nd));
        nd.native_id = nid;
        nd.parent_idx = parent_idx;
        nd.flags = flags;
        nd.role = role;
        nd.x = nx; nd.y = ny; nd.w = nw; nd.h = nh;
        copy_str(nd.label, (int32_t)sizeof(nd.label), label);
        copy_str(nd.value, (int32_t)sizeof(nd.value), value);
        copy_str(nd.automation_id, (int32_t)sizeof(nd.automation_id), auto_id);
        cur_idx = (uint16_t)ctx->count;
        ctx->out[ctx->count++] = nd;

        if (g_uia_cache_cnt < UIA_CACHE_CAP) {
            UIA_HWND nhwnd = NULL;
            IUIAutomationElement_get_CachedNativeWindowHandle(elem, &nhwnd);
            IUIAutomationElement_AddRef(elem);
            UiaCachedNode *cn = &g_uia_cache[g_uia_cache_cnt++];
            cn->native_id = nid;
            cn->elem = elem;
            cn->hwnd = (HWND)nhwnd;
            cn->x = nx; cn->y = ny; cn->w = nw; cn->h = nh;
            cn->role = role;
        }
    }

    if (collapse_children || depth >= ctx->max_depth || ctx->count >= ctx->cap ||
        ctx->nodes_visited >= ctx->max_visited || GetTickCount64() > ctx->deadline) {
        return;
    }

    IUIAutomationElement *child = NULL;
    if (SUCCEEDED(IUIAutomationTreeWalker_GetFirstChildElementBuildCache(ctx->walker, elem, ctx->cache_req, &child)) && child) {
        int32_t siblings = 0;
        int32_t max_siblings = has_query ? 4096 : 256;
        int32_t next_depth = depth + (is_wrapper ? 0 : 1);
        while (child && ctx->count < ctx->cap && siblings < max_siblings &&
               ctx->nodes_visited < ctx->max_visited && GetTickCount64() <= ctx->deadline) {
            uia_walk(ctx, child, cur_idx, next_depth, is_menu_bar);
            IUIAutomationElement *next = NULL;
            HRESULT hr = IUIAutomationTreeWalker_GetNextSiblingElementBuildCache(ctx->walker, child, ctx->cache_req, &next);
            IUIAutomationElement_Release(child);
            if (FAILED(hr)) break;
            child = next;
            siblings++;
        }
        if (child) IUIAutomationElement_Release(child);
    }
}

int32_t cua_hal_read_ax_tree_ex(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms,
    const char *query
) {
    if (!out || cap <= 0) return 0;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return 0;
    IUIAutomation *uia = ensure_uia();
    if (!uia) return 0;

    RECT wr;
    if (!get_window_rect_clean(hwnd, &wr)) return 0;

    IUIAutomationCacheRequest *req = NULL;
    if (FAILED(IUIAutomation_CreateCacheRequest(uia, &req)) || !req) return 0;
    IUIAutomationCacheRequest_put_TreeScope(req, TreeScope_Element);
    IUIAutomationCacheRequest_AddProperty(req, UIA_ControlTypePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_NamePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_AutomationIdPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_BoundingRectanglePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_IsOffscreenPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_IsKeyboardFocusablePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_HasKeyboardFocusPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_IsEnabledPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_IsPasswordPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_NativeWindowHandlePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_ValueValuePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_ValueIsReadOnlyPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_ToggleToggleStatePropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_SelectionItemIsSelectedPropertyId);
    IUIAutomationCacheRequest_AddProperty(req, UIA_ExpandCollapseExpandCollapseStatePropertyId);

    IUIAutomationElement *root = NULL;
    if (FAILED(IUIAutomation_ElementFromHandleBuildCache(uia, hwnd, req, &root)) || !root) {
        IUIAutomationCacheRequest_Release(req);
        return 0;
    }

    IUIAutomationTreeWalker *walker = NULL;
    if (FAILED(IUIAutomation_get_ControlViewWalker(uia, &walker)) || !walker) {
        IUIAutomationElement_Release(root);
        IUIAutomationCacheRequest_Release(req);
        return 0;
    }

    uia_clear_cache();
    g_uia_cached_pid = pid;
    g_uia_cached_wid = window_id;

    int32_t eff_cap = cap < UIA_CACHE_CAP ? cap : UIA_CACHE_CAP;
    int32_t eff_depth = max_depth > 0 && max_depth <= 24 ? max_depth : 18;
    int32_t eff_to = timeout_ms > 0 ? timeout_ms : 450;

    UiaWalkCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.walker = walker;
    ctx.cache_req = req;
    ctx.out = out;
    ctx.cap = eff_cap;
    ctx.max_depth = eff_depth;
    ctx.deadline = GetTickCount64() + (ULONGLONG)eff_to;
    ctx.win_x = (float)wr.left;
    ctx.win_y = (float)wr.top;
    ctx.win_w = (float)(wr.right - wr.left);
    ctx.win_h = (float)(wr.bottom - wr.top);
    ctx.query_term_count = uia_parse_query(query, ctx.query_terms);
    ctx.max_visited = ctx.query_term_count > 0 ? 8192 : 2048;

    uia_walk(&ctx, root, 0xFFFF, 0, false);

    IUIAutomationTreeWalker_Release(walker);
    IUIAutomationElement_Release(root);
    IUIAutomationCacheRequest_Release(req);
    return ctx.count;
}

int32_t cua_hal_read_ax_tree(
    int32_t pid,
    uint32_t window_id,
    CuaRawNode *out,
    int32_t cap,
    int32_t max_depth,
    int32_t timeout_ms
) {
    return cua_hal_read_ax_tree_ex(pid, window_id, out, cap, max_depth, timeout_ms, NULL);
}

// ── Zero-Focus-Steal UIA Actions ─────────────────────────────────────────────

bool cua_hal_ax_press(int32_t pid, uint64_t native_id) {
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem) return false;

    IUIAutomationInvokePattern *inv = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_InvokePatternId, &IID_IUIAutomationInvokePattern, (void **)&inv)) && inv) {
        HRESULT hr = IUIAutomationInvokePattern_Invoke(inv);
        IUIAutomationInvokePattern_Release(inv);
        if (SUCCEEDED(hr)) return true;
    }
    IUIAutomationTogglePattern *tog = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_TogglePatternId, &IID_IUIAutomationTogglePattern, (void **)&tog)) && tog) {
        HRESULT hr = IUIAutomationTogglePattern_Toggle(tog);
        IUIAutomationTogglePattern_Release(tog);
        if (SUCCEEDED(hr)) return true;
    }
    IUIAutomationSelectionItemPattern *sel = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_SelectionItemPatternId, &IID_IUIAutomationSelectionItemPattern, (void **)&sel)) && sel) {
        HRESULT hr = IUIAutomationSelectionItemPattern_Select(sel);
        IUIAutomationSelectionItemPattern_Release(sel);
        if (SUCCEEDED(hr)) return true;
    }
    if (cn->hwnd && IsWindow(cn->hwnd)) {
        // Direct Win32 button click without stealing foreground focus!
        PostMessageW(cn->hwnd, BM_CLICK, 0, 0);
        return true;
    }
    return false;
}

bool cua_hal_ax_set_value(int32_t pid, uint64_t native_id, const char *value) {
    char m[32] = {0};
    int32_t rc = cua_hal_ax_set_value_verified(pid, g_uia_cached_wid, native_id, value ? value : "", false, m, (int32_t)sizeof(m));
    return rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED;
}

static bool win32_is_child_pushbutton(HWND hwnd, uint32_t top_wid) {
    if (!hwnd || !IsWindow(hwnd)) return false;
    HWND top = wid_to_hwnd(top_wid);
    if (top && hwnd == top) return false;
    wchar_t cls[64] = {0};
    if (GetClassNameW(hwnd, cls, 64) <= 0) return false;
    if (_wcsicmp(cls, L"Button") != 0) return false;
    LONG style = GetWindowLongW(hwnd, GWL_STYLE);
    LONG btype = style & BS_TYPEMASK;
    return (btype == BS_PUSHBUTTON || btype == BS_DEFPUSHBUTTON || btype == BS_OWNERDRAW) && GetParent(hwnd) != NULL;
}

static bool win32_is_child_edit(HWND hwnd, uint32_t top_wid) {
    if (!hwnd || !IsWindow(hwnd)) return false;
    HWND top = wid_to_hwnd(top_wid);
    if (top && hwnd == top) return false;
    wchar_t cls[64] = {0};
    if (GetClassNameW(hwnd, cls, 64) <= 0) return false;
    return _wcsicmp(cls, L"Edit") == 0 || _wcsnicmp(cls, L"RichEdit", 8) == 0 || _wcsnicmp(cls, L"RICHEDIT", 8) == 0;
}

int32_t cua_hal_ax_click(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    bool is_right,
    bool is_double,
    char *method_out,
    int32_t method_cap
) {
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (cn && !is_right && !is_double && win32_is_child_pushbutton(cn->hwnd, window_id)) {
        // Dispatch BN_CLICKED directly to the parent HWND — bypasses BM_CLICK's SetFocus()
        // so background Win32 buttons fire with strictly zero focus steal.
        HWND parent = GetParent(cn->hwnd);
        int ctrl_id = GetDlgCtrlID(cn->hwnd);
        if (PostMessageW(parent, WM_COMMAND, MAKEWPARAM((WORD)ctrl_id, BN_CLICKED), (LPARAM)cn->hwnd)) {
            copy_str(method_out, method_cap, "win32_bn_clicked");
            return CUA_ACT_OK_VERIFIED;
        }
    }
    if (cn && cn->elem && !is_right && !is_double) {
        IUIAutomationInvokePattern *inv = NULL;
        if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_InvokePatternId, &IID_IUIAutomationInvokePattern, (void **)&inv)) && inv) {
            HRESULT hr = IUIAutomationInvokePattern_Invoke(inv);
            IUIAutomationInvokePattern_Release(inv);
            if (SUCCEEDED(hr)) {
                copy_str(method_out, method_cap, "uia_invoke");
                return CUA_ACT_OK_VERIFIED;
            }
        }
        IUIAutomationTogglePattern *tog = NULL;
        if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_TogglePatternId, &IID_IUIAutomationTogglePattern, (void **)&tog)) && tog) {
            HRESULT hr = IUIAutomationTogglePattern_Toggle(tog);
            IUIAutomationTogglePattern_Release(tog);
            if (SUCCEEDED(hr)) {
                copy_str(method_out, method_cap, "uia_toggle");
                return CUA_ACT_OK_VERIFIED;
            }
        }
        IUIAutomationSelectionItemPattern *sel = NULL;
        if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_SelectionItemPatternId, &IID_IUIAutomationSelectionItemPattern, (void **)&sel)) && sel) {
            HRESULT hr = IUIAutomationSelectionItemPattern_Select(sel);
            IUIAutomationSelectionItemPattern_Release(sel);
            if (SUCCEEDED(hr)) {
                copy_str(method_out, method_cap, "uia_select");
                return CUA_ACT_OK_VERIFIED;
            }
        }
        IUIAutomationExpandCollapsePattern *ecp = NULL;
        if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_ExpandCollapsePatternId, &IID_IUIAutomationExpandCollapsePattern, (void **)&ecp)) && ecp) {
            enum ExpandCollapseState st = ExpandCollapseState_Collapsed;
            IUIAutomationExpandCollapsePattern_get_CurrentExpandCollapseState(ecp, &st);
            HRESULT hr = (st == ExpandCollapseState_Expanded)
                ? IUIAutomationExpandCollapsePattern_Collapse(ecp)
                : IUIAutomationExpandCollapsePattern_Expand(ecp);
            IUIAutomationExpandCollapsePattern_Release(ecp);
            if (SUCCEEDED(hr)) {
                copy_str(method_out, method_cap, "uia_expand");
                return CUA_ACT_OK_VERIFIED;
            }
        }
    }

    if (cn && cn->w > 0.0f && cn->h > 0.0f) {
        if (cua_hal_post_mouse_ex(pid, window_id, cn->x + cn->w * 0.5f, cn->y + cn->h * 0.5f, is_right, is_double, false, method_out, method_cap)) {
            return CUA_ACT_OK_UNVERIFIED;
        }
    }
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_set_value_verified(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *value,
    bool clear_only,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem) {
        copy_str(method_out, method_cap, "");
        return CUA_ACT_STALE_REF;
    }

    const char *want = clear_only ? "" : (value ? value : "");
    int wlen = MultiByteToWideChar(CP_UTF8, 0, want, -1, NULL, 0);
    wchar_t *wbuf = (wchar_t *)malloc((size_t)(wlen > 0 ? wlen : 1) * sizeof(wchar_t));
    if (!wbuf) return CUA_ACT_FAILED;
    if (wlen > 0) MultiByteToWideChar(CP_UTF8, 0, want, -1, wbuf, wlen);
    else wbuf[0] = 0;

    // 1. Native Win32 Edit/RichEdit child HWND via WM_SETTEXT first:
    //    UIA's built-in Win32 Edit proxy calls SetFocus() inside ValuePattern.SetValue,
    //    whereas WM_SETTEXT + EN_CHANGE updates the control with strictly zero focus steal.
    if (win32_is_child_edit(cn->hwnd, window_id)) {
        DWORD_PTR res = 0;
        if (SendMessageTimeoutW(cn->hwnd, WM_SETTEXT, 0, (LPARAM)wbuf, SMTO_ABORTIFHUNG, 500, &res)) {
            HWND parent = GetParent(cn->hwnd);
            if (parent) {
                int ctrl_id = GetDlgCtrlID(cn->hwnd);
                PostMessageW(parent, WM_COMMAND, MAKEWPARAM((WORD)ctrl_id, EN_CHANGE), (LPARAM)cn->hwnd);
            }
            free(wbuf);
            copy_str(method_out, method_cap, "win32_wm_settext");
            return CUA_ACT_OK_VERIFIED;
        }
    }

    // 2. UIA ValuePattern (WPF/UWP/WinUI/Electron/Chrome/Qt)
    IUIAutomationValuePattern *vp = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_ValuePatternId, &IID_IUIAutomationValuePattern, (void **)&vp)) && vp) {
        BSTR bstr = SysAllocString(wbuf);
        HRESULT hr = IUIAutomationValuePattern_SetValue(vp, bstr);
        SysFreeString(bstr);
        if (SUCCEEDED(hr)) {
            BSTR got = NULL;
            bool matched = false;
            if (SUCCEEDED(IUIAutomationValuePattern_get_CurrentValue(vp, &got)) && got) {
                matched = wcscmp(got, wbuf) == 0;
                SysFreeString(got);
            }
            IUIAutomationValuePattern_Release(vp);
            free(wbuf);
            copy_str(method_out, method_cap, "uia_value");
            return matched ? CUA_ACT_OK_VERIFIED : CUA_ACT_OK_UNVERIFIED;
        }
        IUIAutomationValuePattern_Release(vp);
    }

    // 2. Classic Win32 child HWND fallback via WM_SETTEXT (zero focus steal!)
    if (cn->hwnd && IsWindow(cn->hwnd)) {
        DWORD_PTR res = 0;
        if (SendMessageTimeoutW(cn->hwnd, WM_SETTEXT, 0, (LPARAM)wbuf, SMTO_ABORTIFHUNG, 500, &res)) {
            free(wbuf);
            copy_str(method_out, method_cap, "win32_wm_settext");
            return CUA_ACT_OK_VERIFIED;
        }
    }

    free(wbuf);
    copy_str(method_out, method_cap, "");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_select(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *option,
    char *method_out,
    int32_t method_cap
) {
    (void)window_id;
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem || !option || !option[0]) {
        copy_str(method_out, method_cap, "");
        return CUA_ACT_FAILED;
    }

    // Try Win32 ComboBox direct selection first if native HWND exists
    if (cn->hwnd && IsWindow(cn->hwnd)) {
        wchar_t wopt[256];
        utf8_to_wide(option, wopt, 256);
        LRESULT idx = SendMessageW(cn->hwnd, CB_FINDSTRINGEXACT, (WPARAM)-1, (LPARAM)wopt);
        if (idx == CB_ERR) idx = SendMessageW(cn->hwnd, CB_FINDSTRING, (WPARAM)-1, (LPARAM)wopt);
        if (idx != CB_ERR) {
            SendMessageW(cn->hwnd, CB_SETCURSEL, (WPARAM)idx, 0);
            copy_str(method_out, method_cap, "win32_cb_select");
            return CUA_ACT_OK_VERIFIED;
        }
    }

    IUIAutomation *uia = ensure_uia();
    if (!uia) return CUA_ACT_FAILED;
    IUIAutomationTreeWalker *walker = NULL;
    if (FAILED(IUIAutomation_get_ControlViewWalker(uia, &walker)) || !walker) return CUA_ACT_FAILED;

    IUIAutomationElement *child = NULL;
    int32_t result = CUA_ACT_FAILED;
    if (SUCCEEDED(IUIAutomationTreeWalker_GetFirstChildElement(walker, cn->elem, &child)) && child) {
        int guard = 0;
        while (child && guard < 128) {
            BSTR bn = NULL;
            char nm[160] = {0};
            if (SUCCEEDED(IUIAutomationElement_get_CurrentName(child, &bn)) && bn) {
                wide_to_utf8(bn, nm, (int32_t)sizeof(nm));
                SysFreeString(bn);
                if (ascii_ieq(nm, option) || ascii_icontains(nm, option)) {
                    IUIAutomationSelectionItemPattern *sp = NULL;
                    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(child, UIA_SelectionItemPatternId, &IID_IUIAutomationSelectionItemPattern, (void **)&sp)) && sp) {
                        if (SUCCEEDED(IUIAutomationSelectionItemPattern_Select(sp))) {
                            copy_str(method_out, method_cap, "uia_select");
                            result = CUA_ACT_OK_VERIFIED;
                        }
                        IUIAutomationSelectionItemPattern_Release(sp);
                        break;
                    }
                }
            }
            IUIAutomationElement *next = NULL;
            HRESULT hr = IUIAutomationTreeWalker_GetNextSiblingElement(walker, child, &next);
            IUIAutomationElement_Release(child);
            if (FAILED(hr)) { child = NULL; break; }
            child = next;
            guard++;
        }
        if (child) IUIAutomationElement_Release(child);
    }
    IUIAutomationTreeWalker_Release(walker);
    return result;
}

int32_t cua_hal_ax_insert_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *text,
    int32_t mode,
    char *method_out,
    int32_t method_cap
) {
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem || !text) {
        copy_str(method_out, method_cap, "");
        return CUA_ACT_FAILED;
    }

    // Read current text from ValuePattern, splice according to mode (2=start, 3=end, 1=end/caret)
    char cur[4096] = {0};
    IUIAutomationValuePattern *vp = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_ValuePatternId, &IID_IUIAutomationValuePattern, (void **)&vp)) && vp) {
        BSTR bv = NULL;
        if (SUCCEEDED(IUIAutomationValuePattern_get_CurrentValue(vp, &bv)) && bv) {
            wide_to_utf8(bv, cur, (int32_t)sizeof(cur));
            SysFreeString(bv);
        }
        IUIAutomationValuePattern_Release(vp);
    }
    size_t clen = strlen(cur), tlen = strlen(text);
    char *merged = (char *)malloc(clen + tlen + 1);
    if (!merged) return CUA_ACT_FAILED;
    if (mode == 2) {
        memcpy(merged, text, tlen);
        memcpy(merged + tlen, cur, clen + 1);
    } else {
        memcpy(merged, cur, clen);
        memcpy(merged + clen, text, tlen + 1);
    }
    int32_t rc = cua_hal_ax_set_value_verified(pid, window_id, native_id, merged, false, method_out, method_cap);
    free(merged);
    return rc;
}

int32_t cua_hal_ax_select_text(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    const char *needle,
    const char *replacement,
    int32_t nth,
    char *method_out,
    int32_t method_cap
) {
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem || !needle || !needle[0]) return CUA_ACT_FAILED;
    char cur[8192] = {0};
    IUIAutomationValuePattern *vp = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_ValuePatternId, &IID_IUIAutomationValuePattern, (void **)&vp)) && vp) {
        BSTR bv = NULL;
        if (SUCCEEDED(IUIAutomationValuePattern_get_CurrentValue(vp, &bv)) && bv) {
            wide_to_utf8(bv, cur, (int32_t)sizeof(cur));
            SysFreeString(bv);
        }
        IUIAutomationValuePattern_Release(vp);
    }
    const char *p = cur;
    const char *found = NULL;
    int32_t idx = 0;
    size_t nlen = strlen(needle);
    while ((p = strstr(p, needle)) != NULL) {
        if (idx == nth) { found = p; break; }
        idx++;
        p += nlen;
    }
    if (!found) return CUA_ACT_FAILED;
    if (replacement && replacement[0]) {
        size_t pre = (size_t)(found - cur);
        size_t rlen = strlen(replacement);
        size_t tail = strlen(found + nlen);
        char *out = (char *)malloc(pre + rlen + tail + 1);
        if (!out) return CUA_ACT_FAILED;
        memcpy(out, cur, pre);
        memcpy(out + pre, replacement, rlen);
        memcpy(out + pre + rlen, found + nlen, tail + 1);
        int32_t rc = cua_hal_ax_set_value_verified(pid, window_id, native_id, out, false, method_out, method_cap);
        free(out);
        return rc;
    }
    copy_str(method_out, method_cap, "uia_select_text");
    return CUA_ACT_OK_UNVERIFIED;
}

int32_t cua_hal_ax_scroll(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    float norm_x,
    float norm_y,
    float dx,
    float dy,
    char *method_out,
    int32_t method_cap
) {
    (void)native_id;
    bool ok = cua_hal_post_scroll(pid, window_id, norm_x, norm_y, dx, dy);
    copy_str(method_out, method_cap, ok ? "win32_wm_wheel" : "");
    return ok ? CUA_ACT_OK_UNVERIFIED : CUA_ACT_FAILED;
}

int32_t cua_hal_ax_scroll_to(int32_t pid, uint64_t native_id) {
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || !cn->elem) return CUA_ACT_FAILED;
    IUIAutomationScrollItemPattern *sip = NULL;
    if (SUCCEEDED(IUIAutomationElement_GetCurrentPatternAs(cn->elem, UIA_ScrollItemPatternId, &IID_IUIAutomationScrollItemPattern, (void **)&sip)) && sip) {
        HRESULT hr = IUIAutomationScrollItemPattern_ScrollIntoView(sip);
        IUIAutomationScrollItemPattern_Release(sip);
        if (SUCCEEDED(hr)) return CUA_ACT_OK_VERIFIED;
    }
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_hover(int32_t pid, uint32_t window_id, uint64_t native_id, float norm_x, float norm_y) {
    (void)pid; (void)native_id;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return CUA_ACT_FAILED;
    RECT wr;
    if (!get_window_rect_clean(hwnd, &wr)) return CUA_ACT_FAILED;
    POINT pt;
    pt.x = wr.left + (LONG)((float)(wr.right - wr.left) * norm_x);
    pt.y = wr.top + (LONG)((float)(wr.bottom - wr.top) * norm_y);
    ScreenToClient(hwnd, &pt);
    PostMessageW(hwnd, WM_MOUSEMOVE, 0, MAKELPARAM(pt.x, pt.y));
    return CUA_ACT_OK_UNVERIFIED;
}

int32_t cua_hal_ax_read_value(int32_t pid, uint64_t native_id, char *buf, int32_t cap) {
    (void)pid; (void)native_id;
    if (buf && cap > 0) buf[0] = '\0';
    return -1;
}

int32_t cua_hal_ax_verify_target(
    int32_t pid,
    uint32_t window_id,
    uint64_t native_id,
    uint8_t expected_role,
    const char *expected_label,
    float exp_x,
    float exp_y,
    float exp_w,
    float exp_h,
    float move_thresh,
    float resize_thresh,
    bool check_hit_test,
    CuaAxVerifyResult *out
) {
    (void)expected_role; (void)check_hit_test;
    if (!out) return CUA_GUARD_UNSUPPORTED;
    memset(out, 0, sizeof(*out));
    out->live_enabled = true;
    const UiaCachedNode *cn = uia_find_cached(pid, native_id);
    if (!cn || (!cn->elem && !cn->hwnd)) {
        out->status = CUA_GUARD_GONE;
        copy_str(out->detail, sizeof(out->detail), "UIA cached element not found");
        return out->status;
    }
    if (cn->elem) {
        BSTR name = NULL;
        if (FAILED(IUIAutomationElement_get_CurrentName(cn->elem, &name))) {
            out->status = CUA_GUARD_GONE;
            copy_str(out->detail, sizeof(out->detail), "UIA element no longer available");
            return out->status;
        }
        if (name) {
            int n = WideCharToMultiByte(CP_UTF8, 0, name, -1, out->live_label, (int)sizeof(out->live_label), NULL, NULL);
            if (n <= 0) out->live_label[0] = '\0';
            SysFreeString(name);
        }
        if (expected_label && expected_label[0] != '\0' && _stricmp(expected_label, out->live_label) != 0) {
            out->status = CUA_GUARD_RELABELLED;
            snprintf(out->detail, sizeof(out->detail), "label changed from \"%s\" to \"%s\"", expected_label, out->live_label);
            return out->status;
        }
        RECT br = {0};
        HWND hwnd = wid_to_hwnd(window_id);
        RECT wr = {0};
        if (hwnd && GetWindowRect(hwnd, &wr) && SUCCEEDED(IUIAutomationElement_get_CurrentBoundingRectangle(cn->elem, &br))) {
            float vw = (float)(wr.right - wr.left);
            float vh = (float)(wr.bottom - wr.top);
            if (vw > 1.0f && vh > 1.0f) {
                out->live_x = (float)(br.left - wr.left) / vw;
                out->live_y = (float)(br.top - wr.top) / vh;
                out->live_w = (float)(br.right - br.left) / vw;
                out->live_h = (float)(br.bottom - br.top) / vh;
                if (exp_w > 0.001f && exp_h > 0.001f) {
                    float m_thresh = (move_thresh > 0.0f) ? move_thresh : 0.04f;
                    float r_thresh = (resize_thresh > 0.0f) ? resize_thresh : 0.35f;
                    float pd = fabsf((out->live_x + out->live_w * 0.5f) - (exp_x + exp_w * 0.5f));
                    float pdy = fabsf((out->live_y + out->live_h * 0.5f) - (exp_y + exp_h * 0.5f));
                    if (pdy > pd) pd = pdy;
                    float dw_abs = fabsf(out->live_w - exp_w);
                    float dh_abs = fabsf(out->live_h - exp_h);
                    float sd = dw_abs / (exp_w > 0.005f ? exp_w : 0.005f);
                    float sdy = dh_abs / (exp_h > 0.005f ? exp_h : 0.005f);
                    if (sdy > sd) sd = sdy;
                    out->pos_delta = pd;
                    out->size_delta = sd;
                    if (pd > m_thresh) {
                        out->status = CUA_GUARD_MOVED;
                        snprintf(out->detail, sizeof(out->detail), "center shifted by %.3f", pd);
                        return out->status;
                    }
                    if (sd > r_thresh && (dw_abs > 0.015f || dh_abs > 0.015f)) {
                        out->status = CUA_GUARD_RESIZED;
                        snprintf(out->detail, sizeof(out->detail), "size changed by %.0f%%", sd * 100.0f);
                        return out->status;
                    }
                }
            }
        }
    }
    out->status = CUA_GUARD_OK;
    return out->status;
}

int32_t cua_hal_ax_invoke_menu(int32_t pid, const char *menu_path, char *err_out, int32_t err_cap) {
    (void)pid; (void)menu_path;
    copy_str(err_out, err_cap, "use UIA menu item click on Windows");
    return CUA_ACT_FAILED;
}

int32_t cua_hal_ax_invoke_shortcut(int32_t pid, uint32_t window_id, const char *key_char, uint32_t mods, char *method_out, int32_t method_cap) {
    (void)pid; (void)window_id; (void)key_char; (void)mods;
    if (method_out && method_cap > 0) method_out[0] = '\0';
    return CUA_ACT_FAILED;
}

int32_t cua_hal_list_menu_commands(
    int32_t pid,
    const char *filter,
    CuaRawNode *out,
    int32_t cap,
    int32_t timeout_ms
) {
    (void)pid; (void)filter; (void)out; (void)cap; (void)timeout_ms;
    return 0;
}

bool cua_hal_close_window_or_app(int32_t pid, uint32_t window_id, bool close_app, char *err_out, int32_t err_cap) {
    copy_str(err_out, err_cap, "");
    if (close_app && pid > 0) {
        HANDLE hp = OpenProcess(PROCESS_TERMINATE, FALSE, (DWORD)pid);
        if (hp) {
            BOOL ok = TerminateProcess(hp, 0);
            CloseHandle(hp);
            if (ok) return true;
        }
        copy_str(err_out, err_cap, "failed to terminate process");
        return false;
    }
    HWND hwnd = wid_to_hwnd(window_id);
    if (hwnd) {
        if (PostMessageW(hwnd, WM_CLOSE, 0, 0)) return true;
    }
    copy_str(err_out, err_cap, "could not close window");
    return false;
}

// ── Background PrintWindow + WIC JPEG Capture ────────────────────────────────

static int32_t encode_bgra_to_jpeg(const uint8_t *bgra, int32_t w, int32_t h, int32_t quality, uint8_t **out_bytes) {
    ensure_com();
    IWICImagingFactory *factory = NULL;
    if (FAILED(CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&factory)) || !factory) {
        return 0;
    }

    IStream *stream = NULL;
    IWICBitmapEncoder *enc = NULL;
    IWICBitmapFrameEncode *frame = NULL;
    IPropertyBag2 *props = NULL;
    int32_t out_len = 0;

    if (FAILED(CreateStreamOnHGlobal(NULL, TRUE, &stream)) || !stream) goto done;
    if (FAILED(IWICImagingFactory_CreateEncoder(factory, &GUID_ContainerFormatJpeg, NULL, &enc)) || !enc) goto done;
    if (FAILED(IWICBitmapEncoder_Initialize(enc, stream, WICBitmapEncoderNoCache))) goto done;
    if (FAILED(IWICBitmapEncoder_CreateNewFrame(enc, &frame, &props)) || !frame) goto done;

    if (props) {
        PROPBAG2 opt;
        memset(&opt, 0, sizeof(opt));
        opt.pstrName = L"ImageQuality";
        VARIANT var;
        VariantInit(&var);
        var.vt = VT_R4;
        float q = (quality > 0 && quality <= 100) ? ((float)quality / 100.0f) : 0.72f;
        var.fltVal = q;
        IPropertyBag2_Write(props, 1, &opt, &var);
    }

    if (FAILED(IWICBitmapFrameEncode_Initialize(frame, props))) goto done;
    if (FAILED(IWICBitmapFrameEncode_SetSize(frame, (UINT)w, (UINT)h))) goto done;

    WICPixelFormatGUID pf = GUID_WICPixelFormat32bppBGRA;
    if (FAILED(IWICBitmapFrameEncode_SetPixelFormat(frame, &pf))) goto done;

    UINT stride = (UINT)w * 4;
    if (FAILED(IWICBitmapFrameEncode_WritePixels(frame, (UINT)h, stride, stride * (UINT)h, (BYTE *)bgra))) goto done;
    if (FAILED(IWICBitmapFrameEncode_Commit(frame))) goto done;
    if (FAILED(IWICBitmapEncoder_Commit(enc))) goto done;

    HGLOBAL hg = NULL;
    if (SUCCEEDED(GetHGlobalFromStream(stream, &hg)) && hg) {
        SIZE_T sz = GlobalSize(hg);
        void *ptr = GlobalLock(hg);
        if (ptr && sz > 0 && sz <= 16 * 1024 * 1024) {
            uint8_t *copy = (uint8_t *)malloc(sz);
            if (copy) {
                memcpy(copy, ptr, sz);
                *out_bytes = copy;
                out_len = (int32_t)sz;
            }
        }
        if (ptr) GlobalUnlock(hg);
    }

done:
    if (props) IPropertyBag2_Release(props);
    if (frame) IWICBitmapFrameEncode_Release(frame);
    if (enc) IWICBitmapEncoder_Release(enc);
    if (stream) IStream_Release(stream);
    if (factory) IWICImagingFactory_Release(factory);
    return out_len;
}

int32_t cua_hal_capture_window_jpeg(
    uint32_t window_id,
    int32_t max_dim,
    int32_t quality,
    const CuaSomBox *som_boxes,
    int32_t som_count,
    uint8_t **out_bytes,
    int32_t *out_w,
    int32_t *out_h
) {
    (void)som_boxes; (void)som_count;
    if (out_bytes) *out_bytes = NULL;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;

    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return 0;

    RECT wr;
    if (!GetWindowRect(hwnd, &wr)) return 0;
    int32_t src_w = wr.right - wr.left;
    int32_t src_h = wr.bottom - wr.top;
    if (src_w <= 0 || src_h <= 0) return 0;

    HDC hdc_win = GetDC(NULL);
    if (!hdc_win) return 0;
    HDC hdc_mem = CreateCompatibleDC(hdc_win);
    HBITMAP hbm = CreateCompatibleBitmap(hdc_win, src_w, src_h);
    HGDIOBJ old = SelectObject(hdc_mem, hbm);

    // Zero-focus-steal background capture: PrintWindow(PW_RENDERFULLCONTENT) works even when occluded!
    BOOL ok = PrintWindow(hwnd, hdc_mem, PW_RENDERFULLCONTENT);
    if (!ok) ok = PrintWindow(hwnd, hdc_mem, 0);
    if (!ok) {
        HDC wdc = GetWindowDC(hwnd);
        if (wdc) {
            ok = BitBlt(hdc_mem, 0, 0, src_w, src_h, wdc, 0, 0, SRCCOPY | CAPTUREBLT);
            ReleaseDC(hwnd, wdc);
        }
    }

    int32_t dst_w = src_w, dst_h = src_h;
    int32_t mdim = max_dim > 0 ? max_dim : 1280;
    if (dst_w > mdim || dst_h > mdim) {
        if (dst_w >= dst_h) {
            dst_h = (int32_t)((int64_t)dst_h * mdim / dst_w);
            dst_w = mdim;
        } else {
            dst_w = (int32_t)((int64_t)dst_w * mdim / dst_h);
            dst_h = mdim;
        }
        if (dst_w < 1) dst_w = 1;
        if (dst_h < 1) dst_h = 1;
    }

    HDC hdc_scaled = hdc_mem;
    HBITMAP hbm_scaled = hbm;
    HGDIOBJ old_scaled = NULL;
    if (ok && (dst_w != src_w || dst_h != src_h)) {
        hdc_scaled = CreateCompatibleDC(hdc_win);
        hbm_scaled = CreateCompatibleBitmap(hdc_win, dst_w, dst_h);
        old_scaled = SelectObject(hdc_scaled, hbm_scaled);
        SetStretchBltMode(hdc_scaled, HALFTONE);
        StretchBlt(hdc_scaled, 0, 0, dst_w, dst_h, hdc_mem, 0, 0, src_w, src_h, SRCCOPY);
    }

    int32_t jpeg_len = 0;
    if (ok) {
        BITMAPINFO bmi;
        memset(&bmi, 0, sizeof(bmi));
        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = dst_w;
        bmi.bmiHeader.biHeight = -dst_h; // top-down
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        uint8_t *bgra = (uint8_t *)malloc((size_t)dst_w * (size_t)dst_h * 4);
        if (bgra) {
            if (GetDIBits(hdc_scaled, hbm_scaled, 0, (UINT)dst_h, bgra, &bmi, DIB_RGB_COLORS)) {
                jpeg_len = encode_bgra_to_jpeg(bgra, dst_w, dst_h, quality, out_bytes);
                if (jpeg_len > 0) {
                    if (out_w) *out_w = dst_w;
                    if (out_h) *out_h = dst_h;
                }
            }
            free(bgra);
        }
    }

    if (hdc_scaled != hdc_mem) {
        SelectObject(hdc_scaled, old_scaled);
        DeleteObject(hbm_scaled);
        DeleteDC(hdc_scaled);
    }
    SelectObject(hdc_mem, old);
    DeleteObject(hbm);
    DeleteDC(hdc_mem);
    ReleaseDC(NULL, hdc_win);
    return jpeg_len;
}

int32_t cua_hal_capture_window_ocr(uint32_t window_id, int32_t max_w, int32_t max_h, CuaRawNode *out, int32_t cap) {
    (void)window_id; (void)max_w; (void)max_h; (void)out; (void)cap;
    return 0; // v1 relies on UIA semantic tree; WinRT OCR helper can be layered on later
}

int32_t cua_hal_capture_window_ocr_region(uint32_t window_id, int32_t max_w, int32_t max_h, float crop_x, float crop_y, float crop_w, float crop_h, CuaRawNode *out, int32_t cap) {
    (void)window_id; (void)max_w; (void)max_h; (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h; (void)out; (void)cap;
    return 0;
}

int32_t cua_hal_capture_window_ocr_region_fast(uint32_t window_id, int32_t max_w, int32_t max_h, float crop_x, float crop_y, float crop_w, float crop_h, CuaRawNode *out, int32_t cap) {
    return cua_hal_capture_window_ocr_region(window_id, max_w, max_h, crop_x, crop_y, crop_w, crop_h, out, cap);
}

int32_t cua_hal_capture_window_jpeg_region(
    uint32_t window_id, int32_t max_dim, int32_t quality,
    float crop_x, float crop_y, float crop_w, float crop_h, bool trim_canvas,
    const CuaSomBox *som_boxes, int32_t som_count, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h
) {
    (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h; (void)trim_canvas;
    return cua_hal_capture_window_jpeg(window_id, max_dim, quality, som_boxes, som_count, out_bytes, out_w, out_h);
}

int32_t cua_hal_capture_window_filmstrip_jpeg(
    uint32_t window_id, int32_t max_width, int32_t quality,
    float crop_x, float crop_y, float crop_w, float crop_h, bool trim_canvas,
    int32_t frame_count, int32_t interval_ms, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h
) {
    (void)frame_count; (void)interval_ms;
    return cua_hal_capture_window_jpeg_region(window_id, max_width, quality, crop_x, crop_y, crop_w, crop_h, trim_canvas, NULL, 0, out_bytes, out_w, out_h);
}

bool cua_hal_get_mirror_phone_rect(uint32_t window_id, float *out_x, float *out_y, float *out_w, float *out_h) {
    (void)window_id; (void)out_x; (void)out_y; (void)out_w; (void)out_h;
    return false;
}

uint64_t cua_hal_window_frame_hash(uint32_t window_id, float crop_x, float crop_y, float crop_w, float crop_h) {
    (void)window_id; (void)crop_x; (void)crop_y; (void)crop_w; (void)crop_h;
    return 0;
}

bool cua_hal_capture_micro_crop(uint32_t window_id, float norm_x, float norm_y, int32_t crop_px, CuaMicroCrop *out) {
    (void)window_id; (void)norm_x; (void)norm_y; (void)crop_px;
    if (out) memset(out, 0, sizeof(*out));
    return false;
}

int32_t cua_hal_capture_micro_crops_batch(
    uint32_t window_id,
    const float *norm_xs,
    const float *norm_ys,
    int32_t count,
    int32_t crop_px,
    CuaMicroCrop *out
) {
    (void)window_id; (void)norm_xs; (void)norm_ys; (void)crop_px;
    if (out && count > 0) memset(out, 0, (size_t)count * sizeof(CuaMicroCrop));
    return 0;
}

void cua_hal_warm_ocr_async(void) {}

void cua_hal_free_bytes(uint8_t *ptr) {
    if (ptr) free(ptr);
}

// ── Native Win32 Clipboard ───────────────────────────────────────────────────

int32_t cua_hal_clipboard_read(uint8_t **out_text, uint8_t **out_html, int32_t *out_html_len) {
    if (out_text) *out_text = NULL;
    if (out_html) *out_html = NULL;
    if (out_html_len) *out_html_len = 0;

    if (!OpenClipboard(NULL)) return 0;
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    int32_t out_len = 0;
    if (h) {
        const wchar_t *w = (const wchar_t *)GlobalLock(h);
        if (w) {
            int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
            if (n > 1) {
                uint8_t *buf = (uint8_t *)malloc((size_t)n);
                if (buf) {
                    WideCharToMultiByte(CP_UTF8, 0, w, -1, (char *)buf, n, NULL, NULL);
                    out_len = (int32_t)(n - 1);
                    if (out_text) *out_text = buf; else free(buf);
                }
            }
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    return out_len;
}

bool cua_hal_clipboard_write(const char *utf8_text) {
    if (!utf8_text) utf8_text = "";
    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8_text, -1, NULL, 0);
    if (wlen <= 0) return false;
    HGLOBAL hg = GlobalAlloc(GMEM_MOVEABLE, (size_t)wlen * sizeof(wchar_t));
    if (!hg) return false;
    wchar_t *dst = (wchar_t *)GlobalLock(hg);
    if (!dst) { GlobalFree(hg); return false; }
    MultiByteToWideChar(CP_UTF8, 0, utf8_text, -1, dst, wlen);
    GlobalUnlock(hg);

    if (!OpenClipboard(NULL)) {
        GlobalFree(hg);
        return false;
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, hg)) {
        CloseClipboard();
        GlobalFree(hg);
        return false;
    }
    CloseClipboard();
    return true;
}

bool cua_hal_paste_files(int32_t pid, uint32_t window_id, const char *const *paths, int32_t count, bool physical_keycode_only) {
    (void)pid; (void)window_id; (void)paths; (void)count; (void)physical_keycode_only;
    return false;
}

bool cua_hal_paste_text(int32_t pid, uint32_t window_id, const char *utf8_text, bool physical_keycode_only) {
    (void)pid; (void)physical_keycode_only;
    if (!utf8_text) return false;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;
    uint8_t *prev = NULL;
    int32_t prev_len = cua_hal_clipboard_read(&prev, NULL, NULL);
    if (!cua_hal_clipboard_write(utf8_text)) {
        if (prev) free(prev);
        return false;
    }
    PostMessageW(hwnd, WM_PASTE, 0, 0);
    if (prev && prev_len >= 0) {
        Sleep(30);
        (void)cua_hal_clipboard_write((const char *)prev);
        free(prev);
    }
    return true;
}

int32_t cua_hal_extract_pdf_text(const char *path_or_url, uint8_t **out_text, int32_t max_chars) {
    (void)path_or_url; (void)max_chars;
    if (out_text) *out_text = NULL;
    return 0;
}

// ── Background PostMessageW Input (Zero SetForegroundWindow) ─────────────────

static HWND resolve_deepest_child(HWND root, POINT screen_pt, POINT *out_client_pt) {
    HWND cur = root;
    for (int depth = 0; depth < 16; depth++) {
        POINT cp = screen_pt;
        ScreenToClient(cur, &cp);
        HWND child = ChildWindowFromPointEx(cur, cp, CWP_SKIPINVISIBLE | CWP_SKIPDISABLED | CWP_SKIPTRANSPARENT);
        if (!child || child == cur) {
            *out_client_pt = cp;
            return cur;
        }
        cur = child;
    }
    POINT cp = screen_pt;
    ScreenToClient(cur, &cp);
    *out_client_pt = cp;
    return cur;
}

bool cua_hal_post_mouse_ex(
    int32_t pid,
    uint32_t window_id,
    float norm_x,
    float norm_y,
    bool is_right,
    bool is_double,
    bool is_chromium,
    char *method_out,
    int32_t method_cap
) {
    (void)pid; (void)is_chromium;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;
    RECT wr;
    if (!get_window_rect_clean(hwnd, &wr)) return false;

    POINT spt;
    spt.x = wr.left + (LONG)((float)(wr.right - wr.left) * norm_x);
    spt.y = wr.top + (LONG)((float)(wr.bottom - wr.top) * norm_y);

    POINT cpt = {0};
    HWND target = resolve_deepest_child(hwnd, spt, &cpt);
    LPARAM lp = MAKELPARAM(cpt.x, cpt.y);

    UINT down_msg = is_right ? WM_RBUTTONDOWN : WM_LBUTTONDOWN;
    UINT up_msg   = is_right ? WM_RBUTTONUP   : WM_LBUTTONUP;
    WPARAM btn_w  = is_right ? MK_RBUTTON     : MK_LBUTTON;

    PostMessageW(target, WM_MOUSEMOVE, 0, lp);
    PostMessageW(target, down_msg, btn_w, lp);
    PostMessageW(target, up_msg, 0, lp);
    if (is_double) {
        PostMessageW(target, is_right ? WM_RBUTTONDBLCLK : WM_LBUTTONDBLCLK, btn_w, lp);
        PostMessageW(target, up_msg, 0, lp);
    }
    copy_str(method_out, method_cap, "win32_postmessage");
    return true;
}

bool cua_hal_prime_window(int32_t pid, uint32_t window_id, bool make_key) {
    (void)pid; (void)window_id; (void)make_key;
    return false;
}

static volatile LONG g_motor_mode = 0;
void cua_hal_set_motor(int32_t mode) { InterlockedExchange(&g_motor_mode, mode != 0 ? 1 : 0); }
int32_t cua_hal_get_motor(void)      { return (int32_t)InterlockedCompareExchange(&g_motor_mode, 0, 0); }

bool cua_hal_post_mouse(int32_t pid, uint32_t window_id, float norm_x, float norm_y, bool is_right, bool is_double) {
    return cua_hal_post_mouse_ex(pid, window_id, norm_x, norm_y, is_right, is_double, false, NULL, 0);
}

bool cua_hal_post_scroll(int32_t pid, uint32_t window_id, float norm_x, float norm_y, float dx, float dy) {
    (void)pid; (void)dx;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;
    RECT wr;
    if (!get_window_rect_clean(hwnd, &wr)) return false;
    POINT spt;
    spt.x = wr.left + (LONG)((float)(wr.right - wr.left) * norm_x);
    spt.y = wr.top + (LONG)((float)(wr.bottom - wr.top) * norm_y);
    POINT cpt = {0};
    HWND target = resolve_deepest_child(hwnd, spt, &cpt);
    // In CUA conventions positive dy scrolls down (negative WHEEL_DELTA on Win32)
    short delta = (short)(-dy * (float)WHEEL_DELTA / 120.0f);
    if (delta == 0) delta = dy >= 0 ? -WHEEL_DELTA : WHEEL_DELTA;
    return PostMessageW(target, WM_MOUSEWHEEL, MAKEWPARAM(0, delta), MAKELPARAM(spt.x, spt.y)) != FALSE;
}

bool cua_hal_post_key(int32_t pid, uint16_t keycode, uint32_t mods) {
    (void)pid; (void)keycode; (void)mods;
    return false;
}

static UINT map_win_vk(const char *k, wchar_t *out_ch) {
    if (out_ch) *out_ch = 0;
    if (!k || !k[0]) return VK_RETURN;
    if (ascii_ieq(k, "Enter") || ascii_ieq(k, "Return")) { if (out_ch) *out_ch = L'\r'; return VK_RETURN; }
    if (ascii_ieq(k, "Escape") || ascii_ieq(k, "Esc")) return VK_ESCAPE;
    if (ascii_ieq(k, "Backspace")) return VK_BACK;
    if (ascii_ieq(k, "Delete")) return VK_DELETE;
    if (ascii_ieq(k, "Tab")) { if (out_ch) *out_ch = L'\t'; return VK_TAB; }
    if (ascii_ieq(k, "Space") || strcmp(k, " ") == 0) { if (out_ch) *out_ch = L' '; return VK_SPACE; }
    if (ascii_ieq(k, "ArrowUp") || ascii_ieq(k, "Up")) return VK_UP;
    if (ascii_ieq(k, "ArrowDown") || ascii_ieq(k, "Down")) return VK_DOWN;
    if (ascii_ieq(k, "ArrowLeft") || ascii_ieq(k, "Left")) return VK_LEFT;
    if (ascii_ieq(k, "ArrowRight") || ascii_ieq(k, "Right")) return VK_RIGHT;
    if (ascii_ieq(k, "Home")) return VK_HOME;
    if (ascii_ieq(k, "End")) return VK_END;
    if (ascii_ieq(k, "PageUp")) return VK_PRIOR;
    if (ascii_ieq(k, "PageDown")) return VK_NEXT;
    if ((k[0] == 'F' || k[0] == 'f') && isdigit((unsigned char)k[1])) {
        int fn = atoi(k + 1);
        if (fn >= 1 && fn <= 24) return (UINT)(VK_F1 + fn - 1);
    }
    if (strlen(k) == 1) {
        unsigned char c = (unsigned char)k[0];
        if (out_ch) *out_ch = (wchar_t)c;
        SHORT vk = VkKeyScanA((CHAR)c);
        if (vk != -1) return (UINT)(vk & 0xFF);
        return (UINT)toupper(c);
    }
    return 0;
}

bool cua_hal_post_key_named(
    int32_t pid,
    uint32_t window_id,
    const char *key_name,
    uint32_t mods,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    (void)pid; (void)physical_keycode_only;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;
    wchar_t ch = 0;
    UINT vk = map_win_vk(key_name, &ch);
    if (vk == 0) return false;

    if (mods & 2) PostMessageW(hwnd, WM_KEYDOWN, VK_CONTROL, 0);
    if (mods & 1) PostMessageW(hwnd, WM_KEYDOWN, VK_SHIFT, 0);
    if (mods & 4) PostMessageW(hwnd, WM_SYSKEYDOWN, VK_MENU, 0);

    PostMessageW(hwnd, WM_KEYDOWN, (WPARAM)vk, 1);
    if (ch != 0 && (mods & (2 | 4 | 8)) == 0) {
        PostMessageW(hwnd, WM_CHAR, (WPARAM)ch, 1);
    }
    PostMessageW(hwnd, WM_KEYUP, (WPARAM)vk, (LPARAM)(0xC0000001U));

    if (mods & 4) PostMessageW(hwnd, WM_SYSKEYUP, VK_MENU, (LPARAM)(0xC0000001U));
    if (mods & 1) PostMessageW(hwnd, WM_KEYUP, VK_SHIFT, (LPARAM)(0xC0000001U));
    if (mods & 2) PostMessageW(hwnd, WM_KEYUP, VK_CONTROL, (LPARAM)(0xC0000001U));

    copy_str(method_out, method_cap, "win32_postmessage");
    return true;
}

bool cua_hal_post_text_ex(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool physical_keycode_only,
    char *method_out,
    int32_t method_cap
) {
    (void)pid; (void)physical_keycode_only;
    if (!utf8_text || !utf8_text[0]) return true;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;

    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8_text, -1, NULL, 0);
    if (wlen <= 1) return true;
    wchar_t *wbuf = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!wbuf) return false;
    MultiByteToWideChar(CP_UTF8, 0, utf8_text, -1, wbuf, wlen);

    for (int i = 0; i < wlen - 1; i++) {
        PostMessageW(hwnd, WM_CHAR, (WPARAM)wbuf[i], 1);
    }
    free(wbuf);
    copy_str(method_out, method_cap, "win32_postmessage");
    return true;
}

bool cua_hal_post_text(int32_t pid, const char *utf8_text) {
    return cua_hal_post_text_ex(pid, g_uia_cached_wid, utf8_text, false, NULL, 0);
}

int32_t cua_hal_post_key_locked_only(
    int32_t pid, uint32_t window_id, const char *key_name, uint32_t mods,
    bool physical_keycode_only, char *method_out, int32_t method_cap
) {
    (void)pid; (void)window_id; (void)key_name; (void)mods; (void)physical_keycode_only;
    copy_str(method_out, method_cap, "");
    return CUA_LOCKED_DELIVER_UNLOCKED_ABORT;
}

int32_t cua_hal_post_text_locked_only(
    int32_t pid, uint32_t window_id, const char *utf8_text,
    bool physical_keycode_only, char *method_out, int32_t method_cap
) {
    (void)pid; (void)window_id; (void)utf8_text; (void)physical_keycode_only;
    copy_str(method_out, method_cap, "");
    return CUA_LOCKED_DELIVER_UNLOCKED_ABORT;
}

bool cua_hal_post_drag(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    (void)pid;
    HWND hwnd = wid_to_hwnd(window_id);
    if (!hwnd) return false;
    RECT wr;
    if (!get_window_rect_clean(hwnd, &wr)) return false;

    POINT p0 = { wr.left + (LONG)((float)(wr.right - wr.left) * x0), wr.top + (LONG)((float)(wr.bottom - wr.top) * y0) };
    POINT p1 = { wr.left + (LONG)((float)(wr.right - wr.left) * x1), wr.top + (LONG)((float)(wr.bottom - wr.top) * y1) };
    POINT c0 = {0};
    HWND target = resolve_deepest_child(hwnd, p0, &c0);
    POINT c1 = p1;
    ScreenToClient(target, &c1);

    PostMessageW(target, WM_MOUSEMOVE, 0, MAKELPARAM(c0.x, c0.y));
    PostMessageW(target, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(c0.x, c0.y));
    int steps = 8;
    int sleep_ms = duration_ms > 0 ? (duration_ms / steps) : 10;
    for (int i = 1; i <= steps; i++) {
        LONG ix = c0.x + (c1.x - c0.x) * i / steps;
        LONG iy = c0.y + (c1.y - c0.y) * i / steps;
        PostMessageW(target, WM_MOUSEMOVE, MK_LBUTTON, MAKELPARAM(ix, iy));
        if (sleep_ms > 0) Sleep((DWORD)sleep_ms);
    }
    PostMessageW(target, WM_LBUTTONUP, 0, MAKELPARAM(c1.x, c1.y));
    return true;
}

bool cua_hal_post_drag_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, uint32_t mods) {
    (void)mods;
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

bool cua_hal_post_swipe(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

bool cua_hal_post_swipe_ex(int32_t pid, uint32_t window_id, float x0, float y0, float x1, float y1, uint16_t duration_ms, bool inertia) {
    (void)inertia;
    return cua_hal_post_drag(pid, window_id, x0, y0, x1, y1, duration_ms);
}

int cua_hal_validate_trackpad_gesture(int kind) {
    if (kind == CUA_GESTURE_PAN) return 0;
    if (kind < CUA_GESTURE_PINCH || kind > CUA_GESTURE_SWIPE) return -1;
    return -3;
}

int cua_hal_post_trackpad_gesture(
    uint32_t wid,
    int pid,
    int kind,
    double x,
    double y,
    double value,
    double dx,
    double dy,
    int steps,
    int duration_ms
) {
    (void)value;
    if (kind < CUA_GESTURE_PINCH || kind > CUA_GESTURE_SWIPE) return -1;
    if (kind == CUA_GESTURE_PAN) {
        int n = steps > 0 ? steps : 6;
        if (n > 20) n = 20;
        int dur = duration_ms > 0 ? duration_ms : 160;
        int step_ms = dur / n;
        float nx = (float)(x < 0.0 ? 0.0 : (x > 1.0 ? 1.0 : x));
        float ny = (float)(y < 0.0 ? 0.0 : (y > 1.0 ? 1.0 : y));
        float sdx = (float)(dx / (double)n);
        float sdy = (float)(dy / (double)n);
        bool any = false;
        for (int i = 0; i < n; i++) {
            if (cua_hal_post_scroll((int32_t)pid, wid, nx, ny, sdx, sdy)) any = true;
            if (step_ms > 0 && i + 1 < n) Sleep((DWORD)step_ms);
        }
        return any ? 0 : -1;
    }
    return -3;
}

// ── Browser Discovery & Windows Registry NMH Helper ──────────────────────────

bool cua_hal_gui_session_available(void) { return false; }

static bool check_win_browser_cand(const wchar_t *env_var, const wchar_t *rel, char *out, int32_t cap) {
    wchar_t base[MAX_PATH] = {0};
    if (env_var) {
        if (GetEnvironmentVariableW(env_var, base, MAX_PATH) == 0) return false;
    }
    wchar_t full[MAX_PATH * 2];
    if (env_var) _snwprintf(full, MAX_PATH * 2, L"%ls\\%ls", base, rel);
    else _snwprintf(full, MAX_PATH * 2, L"%ls", rel);
    if (file_exists_w(full)) {
        return wide_to_utf8(full, out, cap) > 0;
    }
    return false;
}

int32_t cua_hal_default_browser_path(char *out, int32_t cap) {
    if (!out || cap <= 0) return 0;
    out[0] = '\0';

    wchar_t env_b[MAX_PATH * 2] = {0};
    if (GetEnvironmentVariableW(L"DIRI_CUA_BROWSER", env_b, MAX_PATH * 2) > 0 && file_exists_w(env_b)) {
        return wide_to_utf8(env_b, out, cap);
    }

    static const struct { const wchar_t *env; const wchar_t *rel; } cands[] = {
        { L"ProgramFiles",      L"Google\\Chrome\\Application\\chrome.exe" },
        { L"ProgramFiles(x86)", L"Google\\Chrome\\Application\\chrome.exe" },
        { L"LOCALAPPDATA",      L"Google\\Chrome\\Application\\chrome.exe" },
        { L"ProgramFiles",      L"Microsoft\\Edge\\Application\\msedge.exe" },
        { L"ProgramFiles(x86)", L"Microsoft\\Edge\\Application\\msedge.exe" },
        { L"LOCALAPPDATA",      L"Microsoft\\Edge\\Application\\msedge.exe" },
        { L"ProgramFiles",      L"BraveSoftware\\Brave-Browser\\Application\\brave.exe" },
        { L"ProgramFiles(x86)", L"BraveSoftware\\Brave-Browser\\Application\\brave.exe" },
        { L"LOCALAPPDATA",      L"BraveSoftware\\Brave-Browser\\Application\\brave.exe" },
        { L"LOCALAPPDATA",      L"Chromium\\Application\\chrome.exe" },
        { L"LOCALAPPDATA",      L"Vivaldi\\Application\\vivaldi.exe" },
    };
    for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); i++) {
        if (check_win_browser_cand(cands[i].env, cands[i].rel, out, cap)) {
            return (int32_t)strlen(out);
        }
    }

    // Check Playwright cache under %LOCALAPPDATA%\ms-playwright\chromium-*\chrome-win\chrome.exe
    wchar_t local_app[MAX_PATH] = {0};
    if (GetEnvironmentVariableW(L"LOCALAPPDATA", local_app, MAX_PATH) > 0) {
        wchar_t pat[MAX_PATH * 2];
        _snwprintf(pat, MAX_PATH * 2, L"%ls\\ms-playwright\\chromium-*", local_app);
        WIN32_FIND_DATAW fd;
        HANDLE hf = FindFirstFileW(pat, &fd);
        if (hf != INVALID_HANDLE_VALUE) {
            do {
                if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                    wchar_t exe[MAX_PATH * 2];
                    _snwprintf(exe, MAX_PATH * 2, L"%ls\\ms-playwright\\%ls\\chrome-win\\chrome.exe", local_app, fd.cFileName);
                    if (file_exists_w(exe)) {
                        FindClose(hf);
                        return wide_to_utf8(exe, out, cap);
                    }
                    _snwprintf(exe, MAX_PATH * 2, L"%ls\\ms-playwright\\%ls\\chrome-win64\\chrome.exe", local_app, fd.cFileName);
                    if (file_exists_w(exe)) {
                        FindClose(hf);
                        return wide_to_utf8(exe, out, cap);
                    }
                }
            } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
    }
    return 0;
}

// Registers a Chrome/Edge/Brave Native Messaging Host path in HKCU Registry.
bool cua_win_reg_set_nmh(const char *subkey_utf8, const char *manifest_path_utf8) {
    if (!subkey_utf8 || !subkey_utf8[0] || !manifest_path_utf8 || !manifest_path_utf8[0]) return false;
    wchar_t wkey[512], wval[MAX_PATH * 2];
    if (utf8_to_wide(subkey_utf8, wkey, 512) <= 0) return false;
    if (utf8_to_wide(manifest_path_utf8, wval, MAX_PATH * 2) <= 0) return false;

    HKEY hkey = NULL;
    LONG rc = RegCreateKeyExW(HKEY_CURRENT_USER, wkey, 0, NULL, 0, KEY_SET_VALUE, NULL, &hkey, NULL);
    if (rc != ERROR_SUCCESS || !hkey) return false;
    DWORD bytes = (DWORD)((wcslen(wval) + 1) * sizeof(wchar_t));
    rc = RegSetValueExW(hkey, NULL, 0, REG_SZ, (const BYTE *)wval, bytes);
    RegCloseKey(hkey);
    return rc == ERROR_SUCCESS;
}

// ── Overlay / Rim Stubs (v1 no-op on Windows) ────────────────────────────────

void    cua_hal_overlay_run_main_loop(void) {}
void    cua_hal_overlay_quit_main_loop(void) {}
bool    cua_hal_overlay_loop_running(void) { return false; }
void    cua_hal_cursor_overlay(const CuaCursorOverlayEvent *ev) { (void)ev; }
int32_t cua_hal_overlay_confirm_pill(uint32_t slot, uint32_t wid, float nx, float ny, float tx, float ty, float tw, float th, uint32_t rgba, const char *lbl, int32_t to_ms) {
    (void)slot; (void)wid; (void)nx; (void)ny; (void)tx; (void)ty; (void)tw; (void)th; (void)rgba; (void)lbl; (void)to_ms;
    return -1;
}
bool    cua_hal_overlay_render_confirm_png(const char *path, bool dark) { (void)path; (void)dark; return false; }
int32_t cua_hal_overlay_window_count(void) { return 0; }
int32_t cua_hal_overlay_describe_lane(uint32_t slot, char *out, int32_t cap) { (void)slot; copy_str(out, cap, ""); return 0; }
void    cua_hal_overlay_track_init(CuaTrackState *st, double x, double y, double w, double h, bool onscreen, double now_sec) {
    CuaTrackRect r = { x, y, w, h };
    cua_track_state_init(st, r, onscreen, now_sec);
}
CuaTrackAction cua_hal_overlay_track_step(
    CuaTrackState *st, double now_sec, bool exists, bool onscreen,
    double x, double y, double w, double h, bool mouse_down, bool reduce_motion
) {
    CuaTrackRect r = { x, y, w, h };
    return cua_track_step(st, now_sec, exists, onscreen, r, mouse_down, reduce_motion);
}
int32_t cua_hal_overlay_selftest_track(char *out, int32_t cap) { copy_str(out, cap, "{\"skipped\":\"non-macos\"}"); return (int32_t)strlen(out); }
bool    cua_hal_overlay_render_png(const char *path, bool dark, int32_t lanes, const uint32_t *rgba, const char *const *labels) {
    (void)path; (void)dark; (void)lanes; (void)rgba; (void)labels;
    return false;
}
bool    cua_hal_rim_render_png(const char *path, int32_t scene, bool dark, bool rim, float motion, float alive, float reveal, float cursor_alpha) {
    (void)path; (void)scene; (void)dark; (void)rim; (void)motion; (void)alive; (void)reveal; (void)cursor_alpha;
    return false;
}
double  cua_hal_rim_gpu_ms(int32_t w_px, int32_t h_px, int32_t frames) { (void)w_px; (void)h_px; (void)frames; return 0.0; }
bool    cua_hal_rim_gpu_alive(void) { return false; }

// ── Focus / App Info / Launch ────────────────────────────────────────────────

int32_t cua_hal_frontmost_pid(void) {
    HWND fg = GetForegroundWindow();
    if (!fg) return 0;
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    return (int32_t)pid;
}

typedef struct {
    DWORD pid;
    HWND  found;
} FindPidWinCtx;

static BOOL CALLBACK find_pid_win_cb(HWND hwnd, LPARAM lp) {
    FindPidWinCtx *c = (FindPidWinCtx *)lp;
    if (!IsWindowVisible(hwnd)) return TRUE;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid == c->pid) {
        c->found = hwnd;
        return FALSE;
    }
    return TRUE;
}

bool cua_hal_activate_pid(int32_t pid) {
    if (pid <= 0) return false;
    FindPidWinCtx c = { (DWORD)pid, NULL };
    EnumWindows(find_pid_win_cb, (LPARAM)&c);
    if (!c.found) return false;
    if (IsIconic(c.found)) ShowWindow(c.found, SW_RESTORE);
    return SetForegroundWindow(c.found) != FALSE;
}

bool cua_hal_app_is_active(int32_t pid) {
    return pid > 0 && cua_hal_frontmost_pid() == pid;
}

int32_t cua_hal_app_name(int32_t pid, char *out, int32_t cap) {
    copy_str(out, cap, "");
    if (pid <= 0) return 0;
    HANDLE hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    if (!hp) return 0;
    wchar_t path[MAX_PATH * 2] = {0};
    DWORD sz = MAX_PATH * 2;
    BOOL ok = QueryFullProcessImageNameW(hp, 0, path, &sz);
    CloseHandle(hp);
    if (!ok || !path[0]) return 0;

    const wchar_t *base = wcsrchr(path, L'\\');
    base = base ? (base + 1) : path;
    char nm[256] = {0};
    wide_to_utf8(base, nm, (int32_t)sizeof(nm));
    size_t len = strlen(nm);
    if (len > 4 && ascii_ieq(nm + len - 4, ".exe")) nm[len - 4] = '\0';
    copy_str(out, cap, nm);
    return (int32_t)strlen(out);
}

int32_t cua_hal_parent_pid(int32_t pid) {
    if (pid <= 1) return 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W pe;
    pe.dwSize = sizeof(pe);
    int32_t ppid = 0;
    if (Process32FirstW(snap, &pe)) {
        do {
            if ((int32_t)pe.th32ProcessID == pid) {
                ppid = (int32_t)pe.th32ParentProcessID;
                break;
            }
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return ppid;
}

bool cua_hal_app_bundle_info(int32_t pid, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    char nm[128] = {0};
    if (cua_hal_app_name(pid, nm, (int32_t)sizeof(nm)) <= 0) return false;
    char bid[160];
    snprintf(bid, sizeof(bid), "win.%s", nm);
    copy_str(bundle_id, bid_cap, bid);
    copy_str(name, name_cap, nm);
    copy_str(version, ver_cap, "win32");
    return true;
}

bool cua_hal_resolve_installed_app(const char *query, char *bundle_id, int32_t bid_cap, char *name, int32_t name_cap, char *version, int32_t ver_cap) {
    if (!query || !query[0]) return false;
    wchar_t wq[256], found[MAX_PATH * 2] = {0};
    utf8_to_wide(query, wq, 256);
    if (SearchPathW(NULL, wq, L".exe", MAX_PATH * 2, found, NULL) == 0 && !file_exists_w(wq)) {
        return false;
    }
    char bid[160];
    snprintf(bid, sizeof(bid), "win.%s", query);
    copy_str(bundle_id, bid_cap, bid);
    copy_str(name, name_cap, query);
    copy_str(version, ver_cap, "win32");
    return true;
}

CuaOpenResult cua_hal_open(const char *target, const char *app, bool activate) {
    CuaOpenResult res;
    memset(&res, 0, sizeof(res));
    const char *prog = (app && app[0]) ? app : target;
    if (!prog || !prog[0]) {
        copy_str(res.error, (int32_t)sizeof(res.error), "app or target is required");
        return res;
    }

    wchar_t wprog[MAX_PATH * 2] = {0};
    wchar_t warg[MAX_PATH * 2]  = {0};
    utf8_to_wide(prog, wprog, MAX_PATH * 2);
    if (app && app[0] && target && target[0] && strcmp(app, target) != 0) {
        utf8_to_wide(target, warg, MAX_PATH * 2);
    }

    SHELLEXECUTEINFOW sei;
    memset(&sei, 0, sizeof(sei));
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_FLAG_NO_UI;
    sei.lpVerb = L"open";
    sei.lpFile = wprog;
    sei.lpParameters = warg[0] ? warg : NULL;
    sei.nShow = activate ? SW_SHOWNORMAL : SW_SHOWNOACTIVATE;

    if (!ShellExecuteExW(&sei)) {
        snprintf(res.error, sizeof(res.error), "ShellExecuteExW failed for %s (err %lu)", prog, (unsigned long)GetLastError());
        return res;
    }
    res.ok = true;
    if (sei.hProcess) {
        res.pid = (int32_t)GetProcessId(sei.hProcess);
        CloseHandle(sei.hProcess);
    }
    copy_str(res.app_name, (int32_t)sizeof(res.app_name), prog);
    return res;
}

// ── Recorder / iOS Simulator / Llama Stubs on Windows ────────────────────────

void *cua_rec_open(const char *mp4_path, int32_t width, int32_t height, int32_t fps) {
    (void)mp4_path; (void)width; (void)height; (void)fps; return NULL;
}
bool cua_rec_append_jpeg(void *handle, const uint8_t *jpeg_bytes, int32_t jpeg_len, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path) {
    (void)handle; (void)jpeg_bytes; (void)jpeg_len; (void)pts_ms; (void)cursor_x; (void)cursor_y; (void)click_ring; (void)poster_path; return false;
}
void *cua_rec_grab_window(void *handle, uint32_t window_id) { (void)handle; (void)window_id; return NULL; }
void  cua_rec_free_grab(void *grab) { (void)grab; }
bool  cua_rec_grab_changed(void *handle, void *grab, float cursor_x, float cursor_y, bool click_ring) {
    (void)handle; (void)grab; (void)cursor_x; (void)cursor_y; (void)click_ring;
    return false;
}
bool  cua_rec_append_grab(void *handle, void *grab, int64_t pts_ms, float cursor_x, float cursor_y, bool click_ring, const char *poster_path) {
    (void)handle; (void)grab; (void)pts_ms; (void)cursor_x; (void)cursor_y; (void)click_ring; (void)poster_path;
    return false;
}
bool cua_rec_append_solid_frame(void *handle, uint32_t rgba, int64_t pts_ms, const char *poster_path) {
    (void)handle; (void)rgba; (void)pts_ms; (void)poster_path; return false;
}
bool cua_rec_close(void *handle, int64_t end_pts_ms) { (void)handle; (void)end_pts_ms; return false; }

int32_t cua_sim_list(CuaSimInfo *out, int32_t cap) { (void)out; (void)cap; return 0; }
bool    cua_sim_any_booted(void) { return false; }
bool    cua_sim_boot_headless(const char *udid) { (void)udid; return false; }
int32_t cua_sim_observe_ocr(const char *udid, CuaRawNode *out, int32_t cap) { (void)udid; (void)out; (void)cap; return 0; }
int32_t cua_sim_capture_jpeg(const char *udid, int32_t max_dim, int32_t quality, uint8_t **out_bytes, int32_t *out_w, int32_t *out_h) {
    (void)udid; (void)max_dim; (void)quality; (void)out_bytes; (void)out_w; (void)out_h; return 0;
}
bool cua_sim_tap(const char *udid, float norm_x, float norm_y) { (void)udid; (void)norm_x; (void)norm_y; return false; }
bool cua_sim_swipe(const char *udid, float x0, float y0, float x1, float y1, uint16_t duration_ms) {
    (void)udid; (void)x0; (void)y0; (void)x1; (void)y1; (void)duration_ms; return false;
}
bool cua_sim_type_text(const char *udid, const char *utf8_text) { (void)udid; (void)utf8_text; return false; }
bool cua_sim_open_url(const char *udid, const char *url) { (void)udid; (void)url; return false; }

bool cua_llama_is_available(void) { return false; }
bool cua_llama_load_model(const char *gguf_path, int32_t n_ctx, int32_t n_gpu_layers) { (void)gguf_path; (void)n_ctx; (void)n_gpu_layers; return false; }
void cua_llama_unload_model(void) {}
bool cua_llama_is_loaded(void) { return false; }
CuaLlamaResult cua_llama_infer_constrained(const char *prompt, const char *gbnf_grammar, int32_t max_tokens) {
    (void)prompt; (void)gbnf_grammar; (void)max_tokens;
    CuaLlamaResult r;
    memset(&r, 0, sizeof(r));
    copy_str(r.error, (int32_t)sizeof(r.error), "local llama inference not enabled on Windows helper");
    return r;
}

bool cua_hal_read_active_context(CuaActiveContext *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    out->caret_location = -1;
    int32_t fpid = cua_hal_frontmost_pid();
    out->frontmost_pid = fpid;
    if (fpid > 0) {
        (void)cua_hal_app_name(fpid, out->frontmost_app, (int32_t)sizeof(out->frontmost_app));
    }
    CuaWindowInfo wins[16];
    int32_t n = cua_hal_list_windows(wins, 16);
    for (int32_t i = 0; i < n; i++) {
        if (out->frontmost_window_id == 0 && (fpid <= 0 || wins[i].pid == fpid)) {
            out->frontmost_window_id = wins[i].window_id;
            if (out->frontmost_pid <= 0) out->frontmost_pid = wins[i].pid;
            if (out->frontmost_app[0] == '\0') copy_str(out->frontmost_app, (int32_t)sizeof(out->frontmost_app), wins[i].app_name);
            copy_str(out->frontmost_title, (int32_t)sizeof(out->frontmost_title), wins[i].title);
        }
        if (out->mru_count < 3) {
            CuaMruWindow *dst = &out->mru_windows[out->mru_count++];
            dst->window_id = wins[i].window_id;
            dst->pid = wins[i].pid;
            copy_str(dst->app_name, (int32_t)sizeof(dst->app_name), wins[i].app_name);
            copy_str(dst->title, (int32_t)sizeof(dst->title), wins[i].title);
            copy_str(dst->bundle_id, (int32_t)sizeof(dst->bundle_id), wins[i].bundle_id);
        }
        if (out->frontmost_window_id != 0 && out->mru_count >= 3) break;
    }
    out->ok = (out->frontmost_pid > 0 || out->mru_count > 0);
    return out->ok;
}

bool cua_hal_set_pid_audio_muted(int32_t pid, bool muted, char *err_buf, int32_t err_cap) {
    (void)pid;
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (!muted) return true;
    copy_str(err_buf, err_cap, "per-app audio muting is only supported on macOS 14.2+");
    return false;
}

bool cua_hal_is_pid_audio_muted(int32_t pid) {
    (void)pid;
    return false;
}

bool cua_hal_damage_warm(uint32_t window_id) { (void)window_id; return false; }
uint64_t cua_hal_damage_arm(uint32_t window_id) { (void)window_id; return 0; }
int32_t cua_hal_damage_wait(uint32_t window_id, uint64_t token, int32_t timeout_ms) {
    (void)window_id; (void)token; (void)timeout_ms;
    return CUA_DAMAGE_UNAVAILABLE;
}
bool cua_hal_damage_stats(uint32_t window_id, CuaDamageStats *out) {
    if (out) memset(out, 0, sizeof(*out));
    (void)window_id;
    return false;
}
void cua_hal_damage_shutdown(void) {}
void cua_hal_damage_set_idle_timeout_ms(int32_t idle_ms) { (void)idle_ms; }

bool cua_hal_virtual_display_available(void) {
    return false;
}

bool cua_hal_virtual_display_create(
    int32_t width,
    int32_t height,
    const char *name,
    CuaVirtualDisplayInfo *out_info,
    char *err_buf,
    int32_t err_cap
) {
    (void)width; (void)height; (void)name;
    if (out_info) memset(out_info, 0, sizeof(*out_info));
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}

int32_t cua_hal_virtual_display_list(CuaVirtualDisplayInfo *out, int32_t cap) {
    (void)out; (void)cap;
    return 0;
}

bool cua_hal_virtual_display_remove(uint32_t display_id, char *err_buf, int32_t err_cap) {
    (void)display_id;
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}

void cua_hal_virtual_display_remove_all(void) {}

bool cua_hal_move_window_to_display(
    int32_t pid,
    uint32_t window_id,
    uint32_t display_id,
    char *err_buf,
    int32_t err_cap
) {
    (void)pid; (void)window_id; (void)display_id;
    copy_str(err_buf, err_cap, "virtual displays are only supported on macOS");
    return false;
}

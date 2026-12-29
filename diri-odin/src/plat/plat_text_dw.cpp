// Text on Windows: DirectWrite shapes, picks fallback fonts and draws coverage. It is part of the system.

#include "win_io.h"
#include "plat.h"
#include "plat_thread.h"

#include <dwrite_3.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_FACES 512

struct Face { IDWriteFontFace *f; bool color; };
struct Style { bool ready; IDWriteTextFormat *fmt; float line; }; // line: of the em

static IDWriteFactory4 *g_dw;
static IDWriteFontCollection *g_fonts;
static Face g_faces[MAX_FACES];
static int32_t g_face_n;
static Style g_styles[16];
static IDWriteTypography *g_tnum;
static wchar_t g_term_font[256] = {0};
static wchar_t g_code_font[256] = {0};
static wchar_t g_ui_font[256] = {0};
static wchar_t g_title_font[256] = {0}; // what came after a ";" in the interface font (style 11)
static plat_mutex g_mu = PLAT_MUTEX_INIT;

static bool start(void) {
    if (g_dw) return true;
    if (FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory4), (IUnknown **)&g_dw))) return false;
    return SUCCEEDED(static_cast<IDWriteFactory *>(g_dw)->GetSystemFontCollection(&g_fonts, FALSE));
}

static const wchar_t *family(int32_t style) {
    static const wchar_t *const ui[] = {L"Segoe UI Variable Text", L"Segoe UI", NULL}, *const mono[] = {L"Cascadia Mono", L"Consolas", NULL};
    static const wchar_t *const math[] = {L"Cambria Math", L"Cambria", NULL}, *const serif[] = {L"Cambria", L"Georgia", NULL};
    if (style == 10 && g_term_font[0]) {
        UINT32 idx = 0;
        BOOL have = FALSE;
        if (SUCCEEDED(g_fonts->FindFamilyName(g_term_font, &idx, &have)) && have) return g_term_font;
    }
    if (style == 3 && g_code_font[0]) {
        UINT32 idx = 0;
        BOOL have = FALSE;
        if (SUCCEEDED(g_fonts->FindFamilyName(g_code_font, &idx, &have)) && have) return g_code_font;
    }
    if (style == 11 && g_title_font[0]) {
        UINT32 idx = 0;
        BOOL have = FALSE;
        if (SUCCEEDED(g_fonts->FindFamilyName(g_title_font, &idx, &have)) && have) return g_title_font;
    }
    if (style != 3 && style != 10 && style != 6 && style != 7 && g_ui_font[0]) {
        UINT32 idx = 0;
        BOOL have = FALSE;
        if (SUCCEEDED(g_fonts->FindFamilyName(g_ui_font, &idx, &have)) && have) return g_ui_font;
        // Built-in Lucida sibling on every Windows install when Lucida Grande isn't present.
        if (_wcsicmp(g_ui_font, L"Lucida Grande") == 0) {
            if (SUCCEEDED(g_fonts->FindFamilyName(L"Lucida Sans Unicode", &idx, &have)) && have) return L"Lucida Sans Unicode";
        }
    }
    const wchar_t *const *l = (style == 3 || style == 10) ? mono : style == 6 ? math : style == 7 ? serif : ui;
    for (const wchar_t *const *p = l; *p; p++) {
        UINT32 i;
        BOOL have = FALSE;
        if (SUCCEEDED(g_fonts->FindFamilyName(*p, &i, &have)) && have) return *p;
    }
    return L"Arial";
}

static Style *style_get(int32_t style) {
    if (style < 0 || style >= 12) style = 0;
    Style *s = &g_styles[style];
    if (s->ready || !start()) return s;
    s->ready = true;
    s->line = 1.33f;
    const wchar_t *name = family(style);
    DWRITE_FONT_WEIGHT w = style == 8 || style == 11 ? DWRITE_FONT_WEIGHT_BOLD : style == 1 ? DWRITE_FONT_WEIGHT_MEDIUM : style == 2 || style == 5 ? DWRITE_FONT_WEIGHT_SEMI_BOLD : DWRITE_FONT_WEIGHT_NORMAL;
    if (style == 1 && wcscmp(name, L"Segoe UI") == 0) w = DWRITE_FONT_WEIGHT_SEMI_BOLD; // it has no medium, and normal would lose the emphasis
    DWRITE_FONT_STYLE it = style == 4 || style == 5 || style == 7 ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL;
    wchar_t locale[LOCALE_NAME_MAX_LENGTH];
    if (!GetUserDefaultLocaleName(locale, LOCALE_NAME_MAX_LENGTH)) wcscpy(locale, L"en-us");
    if (SUCCEEDED(g_dw->CreateTextFormat(name, NULL, w, it, DWRITE_FONT_STRETCH_NORMAL, 16, locale, &s->fmt))) s->fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    UINT32 i;
    BOOL have;
    IDWriteFontFamily *fam = NULL;
    IDWriteFont *font = NULL;
    if (SUCCEEDED(g_fonts->FindFamilyName(name, &i, &have)) && have && SUCCEEDED(g_fonts->GetFontFamily(i, &fam)) && SUCCEEDED(fam->GetFirstMatchingFont(w, DWRITE_FONT_STRETCH_NORMAL, it, &font))) {
        DWRITE_FONT_METRICS m;
        font->GetMetrics(&m);
        s->line = (float)(m.ascent + m.descent + m.lineGap) / (float)m.designUnitsPerEm;
        if (style == 6) s->line = 1.2f; // a math font's own line leaves room for whole integrals
        font->Release();
    }
    if (fam) fam->Release();
    return s;
}

static PLAT_THREAD_FN warm(void *) {
    plat_lock(&g_mu);
    style_get(0);
    plat_unlock(&g_mu);
    return PLAT_THREAD_END;
}
extern "C" void txt_warm(void) {
    static bool asked;
    if (!asked) { asked = true; plat_thread(warm, NULL); }
}

static bool same_face(IDWriteFontFace *a, IDWriteFontFace *b) {
    if (a == b) return true;
    if (a->GetIndex() != b->GetIndex() || a->GetSimulations() != b->GetSimulations() || a->GetGlyphCount() != b->GetGlyphCount()) return false;
    IDWriteFontFace5 *a5 = NULL;
    BOOL eq = FALSE;
    if (SUCCEEDED(a->QueryInterface(__uuidof(IDWriteFontFace5), (void **)&a5))) { eq = a5->Equals(b); a5->Release(); }
    return eq != FALSE;
}

static int32_t face_index(IDWriteFontFace *f) {
    for (int32_t i = 0; i < g_face_n; i++) if (g_faces[i].f == f) return i;
    for (int32_t i = 0; i < g_face_n; i++) if (same_face(g_faces[i].f, f)) return i;
    if (g_face_n == MAX_FACES) return 0;
    IDWriteFontFace2 *f2 = NULL;
    bool color = false;
    if (SUCCEEDED(f->QueryInterface(__uuidof(IDWriteFontFace2), (void **)&f2))) { color = f2->IsColorFont() != FALSE; f2->Release(); }
    f->AddRef();
    g_faces[g_face_n] = {f, color};
    return g_face_n++;
}

// Collects the glyphs a layout would draw.
struct Collect final : IDWriteTextRenderer {
    PlatGlyph *out;
    int32_t cap, n;
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void **p) override { // saying yes to a newer renderer would have its methods called
        bool ok = id == __uuidof(IUnknown) || id == __uuidof(IDWritePixelSnapping) || id == __uuidof(IDWriteTextRenderer);
        *p = ok ? this : NULL;
        return ok ? S_OK : E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return 1; }
    ULONG STDMETHODCALLTYPE Release() override { return 1; }
    HRESULT STDMETHODCALLTYPE IsPixelSnappingDisabled(void *, BOOL *off) override { *off = TRUE; return S_OK; }
    HRESULT STDMETHODCALLTYPE GetCurrentTransform(void *, DWRITE_MATRIX *m) override { *m = {1, 0, 0, 1, 0, 0}; return S_OK; }
    HRESULT STDMETHODCALLTYPE GetPixelsPerDip(void *, FLOAT *d) override { *d = 1; return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawGlyphRun(void *, FLOAT x, FLOAT, DWRITE_MEASURING_MODE, const DWRITE_GLYPH_RUN *r, const DWRITE_GLYPH_RUN_DESCRIPTION *, IUnknown *) override {
        if (!out || !r->glyphCount) return S_OK;
        uint32_t face = (uint32_t)face_index(r->fontFace);
        bool rtl = (r->bidiLevel & 1) != 0;
        for (UINT32 i = 0; i < r->glyphCount && n < cap; i++) {
            float adv = r->glyphAdvances ? r->glyphAdvances[i] : 0, dx = r->glyphOffsets ? r->glyphOffsets[i].advanceOffset : 0, dy = r->glyphOffsets ? r->glyphOffsets[i].ascenderOffset : 0;
            if (rtl) x -= adv;
            out[n++] = {face, r->glyphIndices[i], x + (rtl ? -dx : dx), dy};
            if (!rtl) x += adv;
        }
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawUnderline(void *, FLOAT, FLOAT, const DWRITE_UNDERLINE *, IUnknown *) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawStrikethrough(void *, FLOAT, FLOAT, const DWRITE_STRIKETHROUGH *, IUnknown *) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE DrawInlineObject(void *, FLOAT, FLOAT, IDWriteInlineObject *, BOOL, BOOL, IUnknown *) override { return S_OK; }
};

extern "C" int32_t txt_shape(const char *s, int32_t len, float pt, int32_t style, PlatGlyph *out, int32_t cap, float *width) {
    wchar_t few[512], *w = few;
    *width = 0;
    if (len > 512) w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)len);
    int n = w ? MultiByteToWideChar(CP_UTF8, 0, s, len, w, len > 512 ? len : 512) : 0;
    for (int i = 0; i < n; i++) if (w[i] < 0x20 || w[i] == 0x2028 || w[i] == 0x2029) w[i] = ' '; // one line
    Collect c;
    c.out = out;
    c.cap = cap;
    c.n = 0;
    plat_lock(&g_mu);
    Style *st = style_get(style);
    IDWriteTextLayout *l = NULL;
    if (n && st->fmt && SUCCEEDED(g_dw->CreateTextLayout(w, (UINT32)n, st->fmt, 1e6f, 1e4f, &l))) {
        DWRITE_TEXT_RANGE all = {0, (UINT32)n};
        l->SetFontSize(pt, all);
        if (style == 9) {
            if (!g_tnum && SUCCEEDED(g_dw->CreateTypography(&g_tnum))) {
                DWRITE_FONT_FEATURE f = { DWRITE_FONT_FEATURE_TAG_TABULAR_FIGURES, 1 };
                g_tnum->AddFontFeature(f);
            }
            if (g_tnum) l->SetTypography(g_tnum, all);
        }
        DWRITE_TEXT_METRICS m;
        if (SUCCEEDED(l->GetMetrics(&m))) *width = m.widthIncludingTrailingWhitespace;
        if (out) l->Draw(NULL, &c, 0, 0);
        l->Release();
    }
    plat_unlock(&g_mu);
    if (w != few) free(w);
    return c.n;
}

// One run's coverage. The caller frees *px.
static bool coverage(const DWRITE_GLYPH_RUN *r, float x, RECT *box, uint8_t **px) {
    IDWriteGlyphRunAnalysis *a = NULL;
    *px = NULL;
    if (FAILED(g_dw->CreateGlyphRunAnalysis(r, NULL, DWRITE_RENDERING_MODE1_NATURAL_SYMMETRIC, DWRITE_MEASURING_MODE_NATURAL, DWRITE_GRID_FIT_MODE_DEFAULT, DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE, x, 0, &a))) return false;
    bool ok = SUCCEEDED(a->GetAlphaTextureBounds(DWRITE_TEXTURE_ALIASED_1x1, box)) && box->right > box->left && box->bottom > box->top && box->right - box->left < 1024 && box->bottom - box->top < 1024;
    if (ok) {
        UINT32 size = (UINT32)((box->right - box->left) * (box->bottom - box->top));
        *px = (uint8_t *)malloc(size);
        ok = *px && SUCCEEDED(a->CreateAlphaTexture(DWRITE_TEXTURE_ALIASED_1x1, box, *px, size));
        if (!ok) { free(*px); *px = NULL; }
    }
    a->Release();
    return ok;
}

// An emoji: its layers, one over the other.
static bool raster_color(const DWRITE_GLYPH_RUN *r, float x, PlatBitmap *out) {
    IDWriteColorGlyphRunEnumerator *e = NULL;
    if (FAILED(static_cast<IDWriteFactory2 *>(g_dw)->TranslateColorGlyphRun(0, 0, r, NULL, DWRITE_MEASURING_MODE_NATURAL, NULL, 0, &e))) return false;
    struct Layer { RECT b; uint8_t *px; DWRITE_COLOR_F c; } layers[128];
    int n = 0;
    RECT all = {LONG_MAX, LONG_MAX, LONG_MIN, LONG_MIN};
    BOOL more = FALSE;
    while (n < 128 && SUCCEEDED(e->MoveNext(&more)) && more) {
        const DWRITE_COLOR_GLYPH_RUN *g;
        if (FAILED(e->GetCurrentRun(&g))) break;
        Layer *l = &layers[n];
        if (!coverage(&g->glyphRun, x + g->baselineOriginX, &l->b, &l->px)) continue;
        l->c = g->runColor;
        if (g->paletteIndex == 0xFFFF) l->c = {0.5f, 0.5f, 0.5f, 1};
        if (l->b.left < all.left) all.left = l->b.left;
        if (l->b.top < all.top) all.top = l->b.top;
        if (l->b.right > all.right) all.right = l->b.right;
        if (l->b.bottom > all.bottom) all.bottom = l->b.bottom;
        n++;
    }
    e->Release();
    if (!n) return false;
    int32_t w = all.right - all.left, h = all.bottom - all.top;
    float *acc = (float *)calloc((size_t)(w * h), 16);
    uint8_t *px = (uint8_t *)malloc((size_t)(w * h) * 4);
    for (int i = 0; i < n; i++) {
        Layer *l = &layers[i];
        int32_t lw = l->b.right - l->b.left;
        for (int32_t y = l->b.top; acc && y < l->b.bottom; y++) for (int32_t xx = l->b.left; xx < l->b.right; xx++) {
            float a = (float)l->px[(y - l->b.top) * lw + xx - l->b.left] / 255.0f * l->c.a, *d = acc + ((y - all.top) * w + xx - all.left) * 4;
            d[0] = l->c.r * a + d[0] * (1 - a);
            d[1] = l->c.g * a + d[1] * (1 - a);
            d[2] = l->c.b * a + d[2] * (1 - a);
            d[3] = a + d[3] * (1 - a);
        }
        free(l->px);
    }
    for (int32_t i = 0; acc && px && i < w * h; i++) {
        float a = acc[i * 4 + 3];
        for (int k = 0; k < 3; k++) px[i * 4 + k] = a > 0 ? (uint8_t)lroundf(fminf(acc[i * 4 + k] / a, 1) * 255) : 0;
        px[i * 4 + 3] = (uint8_t)lroundf(fminf(a, 1) * 255);
    }
    free(acc);
    *out = {(int32_t)all.left, (int32_t)-all.top, w, h, true, px};
    return px != NULL;
}

extern "C" bool txt_raster(uint32_t face, uint32_t id, float pt, float scale, int32_t phase, PlatBitmap *out) {
    plat_lock(&g_mu);
    bool ok = false;
    if (g_dw && face < (uint32_t)g_face_n) {
        UINT16 glyph = (UINT16)id;
        FLOAT adv = 0;
        DWRITE_GLYPH_RUN r = {};
        r.fontFace = g_faces[face].f;
        r.fontEmSize = pt * scale;
        r.glyphCount = 1;
        r.glyphIndices = &glyph;
        r.glyphAdvances = &adv;
        float x = (float)phase * 0.25f;
        RECT b;
        uint8_t *px;
        if (g_faces[face].color && raster_color(&r, x, out)) ok = true;
        else if (coverage(&r, x, &b, &px)) {
            *out = {(int32_t)b.left, (int32_t)-b.top, (int32_t)(b.right - b.left), (int32_t)(b.bottom - b.top), false, px};
            ok = true;
        }
    }
    plat_unlock(&g_mu);
    return ok;
}

extern "C" float txt_line_height(float pt, int32_t style) {
    plat_lock(&g_mu);
    float h = style_get(style)->line * pt;
    plat_unlock(&g_mu);
    return h > 0 ? h : pt * 1.33f;
}

static bool txt_set_style_font_dw(wchar_t *dst, int32_t style_idx, const char *family_utf8) {
    wchar_t next[256] = {0};
    if (family_utf8 && family_utf8[0]) {
        MultiByteToWideChar(CP_UTF8, 0, family_utf8, -1, next, 255);
        next[255] = 0;
    }
    plat_lock(&g_mu);
    if (wcscmp(dst, next) == 0) {
        plat_unlock(&g_mu);
        return false;
    }
    wcsncpy(dst, next, 255);
    dst[255] = 0;
    Style *s = &g_styles[style_idx];
    if (s->fmt) { s->fmt->Release(); s->fmt = NULL; }
    s->ready = false;
    plat_unlock(&g_mu);
    return true;
}

extern "C" bool txt_set_terminal_font(const char *family_utf8) {
    return txt_set_style_font_dw(g_term_font, 10, family_utf8);
}

extern "C" bool txt_set_code_font(const char *family_utf8) {
    return txt_set_style_font_dw(g_code_font, 3, family_utf8);
}

extern "C" bool txt_set_ui_font(const char *family_utf8) {
    wchar_t next[256] = {0};
    if (family_utf8 && family_utf8[0]) {
        MultiByteToWideChar(CP_UTF8, 0, family_utf8, -1, next, 255);
        next[255] = 0;
    }
    wchar_t title[256] = {0};
    if (wchar_t *at = wcschr(next, L';')) {
        wcscpy(title, at + 1);
        *at = 0;
    }
    plat_lock(&g_mu);
    if (wcscmp(g_ui_font, next) == 0 && wcscmp(g_title_font, title) == 0) {
        plat_unlock(&g_mu);
        return false;
    }
    wcsncpy(g_ui_font, next, 255);
    g_ui_font[255] = 0;
    wcscpy(g_title_font, title);
    static const int32_t ui_styles[] = {0, 1, 2, 4, 5, 8, 9, 11};
    for (size_t i = 0; i < sizeof(ui_styles) / sizeof(ui_styles[0]); i++) {
        Style *s = &g_styles[ui_styles[i]];
        if (s->fmt) { s->fmt->Release(); s->fmt = NULL; }
        s->ready = false;
    }
    plat_unlock(&g_mu);
    return true;
}

struct DwFontItem { char *name; bool mono; };

static int dw_font_cmp(const void *a, const void *b) {
    return _stricmp(((const DwFontItem *)a)->name, ((const DwFontItem *)b)->name);
}

static bool dw_font_is_ascii_fixed(IDWriteFont *font) {
    IDWriteFont1 *f1 = NULL;
    if (SUCCEEDED(font->QueryInterface(__uuidof(IDWriteFont1), (void **)&f1))) {
        bool m = f1->IsMonospacedFont() != FALSE;
        f1->Release();
        if (m) return true;
    }
    IDWriteFontFace *face = NULL;
    if (FAILED(font->CreateFontFace(&face)) || !face) return false;
    UINT32 cps[4] = { 'i', 'M', 'l', 'W' };
    UINT16 gids[4] = {0};
    DWRITE_GLYPH_METRICS gm[4] = {};
    bool ok = false;
    if (SUCCEEDED(face->GetGlyphIndices(cps, 4, gids)) && gids[0] && gids[1] && gids[2] && gids[3] &&
        SUCCEEDED(face->GetDesignGlyphMetrics(gids, 4, gm, FALSE))) {
        ok = gm[1].advanceWidth > 0 && gm[0].advanceWidth == gm[1].advanceWidth && gm[2].advanceWidth == gm[3].advanceWidth;
    }
    face->Release();
    return ok;
}

extern "C" int32_t txt_list_fonts(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    plat_lock(&g_mu);
    if (!start()) { plat_unlock(&g_mu); out_buf[0] = 0; return 0; }
    UINT32 n = g_fonts->GetFontFamilyCount();
    DwFontItem *items = (DwFontItem *)malloc(sizeof(DwFontItem) * (size_t)(n + 1));
    int32_t count = 0;
    for (UINT32 i = 0; items && i < n; i++) {
        IDWriteFontFamily *fam = NULL;
        if (FAILED(g_fonts->GetFontFamily(i, &fam)) || !fam) continue;
        IDWriteLocalizedStrings *names = NULL;
        if (SUCCEEDED(fam->GetFamilyNames(&names)) && names) {
            UINT32 idx = 0;
            BOOL exists = FALSE;
            if (FAILED(names->FindLocaleName(L"en-us", &idx, &exists)) || !exists) idx = 0;
            UINT32 wlen = 0;
            if (SUCCEEDED(names->GetStringLength(idx, &wlen)) && wlen > 0 && wlen < 250) {
                wchar_t wbuf[256] = {0};
                if (SUCCEEDED(names->GetString(idx, wbuf, wlen + 1))) {
                    char u8[512] = {0};
                    int ulen = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int)wlen, u8, 511, NULL, NULL);
                    if (ulen > 0) {
                        bool mono = false;
                        IDWriteFont *font = NULL;
                        if (SUCCEEDED(fam->GetFirstMatchingFont(DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, &font)) && font) {
                            mono = dw_font_is_ascii_fixed(font);
                            font->Release();
                        }
                        items[count++] = { _strdup(u8), mono };
                    }
                }
            }
            names->Release();
        }
        fam->Release();
    }
    plat_unlock(&g_mu);
    if (count > 1) qsort(items, (size_t)count, sizeof(DwFontItem), dw_font_cmp);
    int32_t pos = 0;
    for (int32_t i = 0; i < count; i++) {
        int32_t ulen = (int32_t)strlen(items[i].name);
        if (pos + 2 + ulen + 1 < cap) {
            out_buf[pos++] = items[i].mono ? 'M' : 'P';
            out_buf[pos++] = '\t';
            memcpy(out_buf + pos, items[i].name, (size_t)ulen);
            pos += ulen;
            out_buf[pos++] = '\n';
        }
        free(items[i].name);
    }
    free(items);
    out_buf[pos] = 0;
    return pos;
}

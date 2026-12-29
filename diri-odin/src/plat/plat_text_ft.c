// Text on Linux: fontconfig picks the fonts, HarfBuzz shapes, FreeType draws. The three every
// desktop already has, so nothing is bundled.

#include "plat.h"
#include "plat_thread.h"

#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_OUTLINE_H
#include FT_BITMAP_H
#include <hb.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

const char *plat_ui_font(void);   // plat_linux.c: the desktop's interface font, or ""
uint8_t *plat_resize_rgba(const uint8_t *px, int32_t w, int32_t h, int32_t pw, int32_t ph);

typedef struct {
    char *file;
    int index;
    FT_Face ft;
    hb_font_t *hb;
    float upem;
    float ascent, descent; // of the em
    bool color, embolden, slant;
} Face;

typedef struct {
    bool ready;
    int32_t first;         // index in g_faces
    FcFontSet *rest;       // what else to try, best first
    int32_t *rest_face;    // index in g_faces, -1 until used
    int32_t miss[16];      // characters found to be in no font
    int32_t miss_n;
} Style;

#define MAX_FACES 256
static Face g_faces[MAX_FACES];
static int32_t g_face_n;
static Style g_styles[16];
static FT_Library g_ft;
static int32_t g_emoji = -2; // -2: not looked for, -1: none
static char g_term_font[256] = {0};
static char g_code_font[256] = {0};
static char g_ui_font_override[256] = {0}; // may hold a second family for titles, after a ";" (style 11)
static plat_mutex g_mu = PLAT_MUTEX_INIT; // FreeType faces belong to one thread at a time

static int32_t face_add(FcPattern *p, int32_t style) {
    FcChar8 *file = NULL;
    int index = 0, weight = FC_WEIGHT_REGULAR, slant = 0;
    FcBool color = FcFalse, variable = FcFalse;
    if (FcPatternGetString(p, FC_FILE, 0, &file) != FcResultMatch) return -1;
    FcPatternGetInteger(p, FC_INDEX, 0, &index);
    FcPatternGetBool(p, FC_COLOR, 0, &color);
    FcPatternGetBool(p, FC_VARIABLE, 0, &variable);
    FcPatternGetInteger(p, FC_WEIGHT, 0, &weight);
    FcPatternGetInteger(p, FC_SLANT, 0, &slant);
    bool embolden = (style == 2 || style == 5 || style == 8 || style == 11) && weight < FC_WEIGHT_MEDIUM && !variable && !color;
    bool slanted = (style == 4 || style == 5 || style == 7) && slant == FC_SLANT_ROMAN && !color;
    for (int32_t i = 0; i < g_face_n; i++) {
        Face *f = &g_faces[i];
        if (f->index == index && f->embolden == embolden && f->slant == slanted && strcmp(f->file, (char *)file) == 0) return i;
    }
    if (g_face_n == MAX_FACES) return -1;
    FT_Face ft;
    if (FT_New_Face(g_ft, (char *)file, index, &ft)) return -1;
    hb_blob_t *blob = hb_blob_create_from_file((char *)file);
    hb_face_t *hf = hb_face_create(blob, (unsigned)(index & 0xFFFF));
    hb_font_t *hb = hb_font_create(hf);
    float upem = (float)hb_face_get_upem(hf);
    hb_font_set_scale(hb, (int)upem, (int)upem);
    if (index >> 16) hb_font_set_var_named_instance(hb, (unsigned)(index >> 16) - 1);
    hb_face_destroy(hf);
    hb_blob_destroy(blob);
    Face *f = &g_faces[g_face_n];
    *f = (Face){.file = strdup((char *)file), .index = index, .ft = ft, .hb = hb, .upem = upem, .color = color || FT_HAS_COLOR(ft), .embolden = embolden, .slant = slanted};
    hb_font_extents_t ext;
    if (hb_font_get_h_extents(hb, &ext)) {
        f->ascent = (float)ext.ascender / upem;
        f->descent = (float)-ext.descender / upem;
        f->descent += (float)ext.line_gap / upem;
    } else {
        f->ascent = 0.95f;
        f->descent = 0.25f;
    }
    return g_face_n++;
}

static FcPattern *style_pattern(int32_t style) {
    FcPattern *p = FcPatternCreate();
    if (style == 10 && g_term_font[0]) {
        // Custom terminal font: do not force FC_SPACING=FC_MONO because Nerd Fonts with wide
        // icons are tagged FC_DUAL or proportional and would otherwise be rejected by fontconfig.
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)g_term_font);
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"monospace");
    } else if (style == 3 && g_code_font[0]) {
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)g_code_font);
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"monospace");
    } else if (style == 3 || style == 10) {
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"monospace");
        FcPatternAddInteger(p, FC_SPACING, FC_MONO);
    } else if (style == 6 || style == 7) {
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)(style == 6 ? "STIX Two Math" : "STIX Two Text"));
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"serif");
    } else {
        if (g_ui_font_override[0]) {
            char own[256];
            snprintf(own, sizeof own, "%s", g_ui_font_override);
            char *title = strchr(own, ';');
            if (title) *title++ = 0;
            if (style == 11 && title && *title) FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)title);
            FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)own);
            if (strcasecmp(g_ui_font_override, "Lucida Grande") == 0) {
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"Lucida Sans Unicode");
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"DejaVu Sans");
            } else if (strcasecmp(g_ui_font_override, "Segoe UI") == 0) {
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"Selawik");
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"Carlito");
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"Liberation Sans");
                FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"Noto Sans");
            }
        }
        const char *ui = plat_ui_font();
        if (ui[0]) FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)ui);
        // The desktops' own fonts, for a session that names none or one that isn't installed.
        static const char *const known[] = {"Adwaita Sans", "Inter", "Cantarell", "Ubuntu Sans", "Ubuntu", "Noto Sans"};
        for (size_t i = 0; i < sizeof known / sizeof known[0]; i++) FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)known[i]);
        FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"sans-serif");
    }
    int weight = style == 8 || style == 11 ? FC_WEIGHT_BOLD : style == 1 ? FC_WEIGHT_MEDIUM : style == 2 || style == 5 ? FC_WEIGHT_DEMIBOLD : FC_WEIGHT_REGULAR;
    FcPatternAddInteger(p, FC_WEIGHT, weight);
    FcPatternAddInteger(p, FC_SLANT, style == 4 || style == 5 || style == 7 ? FC_SLANT_ITALIC : FC_SLANT_ROMAN);
    FcPatternAddBool(p, FC_SCALABLE, FcTrue);
    FcConfigSubstitute(NULL, p, FcMatchPattern);
    FcDefaultSubstitute(p);
    return p;
}

static void start(void) { if (!g_ft) { FcInit(); FT_Init_FreeType(&g_ft); } } // with the lock held

static PLAT_THREAD_FN warm(void *arg) {
    (void)arg;
    plat_lock(&g_mu);
    start();
    plat_unlock(&g_mu);
    return PLAT_THREAD_END;
}
void txt_warm(void) {
    static bool asked;
    if (!asked) { asked = true; plat_thread(warm, NULL); }
}

static Style *style_get(int32_t style) {
    if (style < 0 || style >= 12) style = 0;
    Style *s = &g_styles[style];
    if (s->ready) return s;
    start();
    FcPattern *p = style_pattern(style);
    FcResult r;
    FcPattern *m = FcFontMatch(NULL, p, &r);
    s->first = m ? face_add(m, style) : -1;
    if (m) FcPatternDestroy(m);
    FcPatternDestroy(p);
    s->ready = true;
    return s;
}

static int32_t emoji_face(void) {
    if (g_emoji != -2) return g_emoji;
    g_emoji = -1;
    FcPattern *p = FcPatternCreate();
    FcPatternAddString(p, FC_FAMILY, (const FcChar8 *)"emoji");
    FcPatternAddBool(p, FC_COLOR, FcTrue);
    FcConfigSubstitute(NULL, p, FcMatchPattern);
    FcDefaultSubstitute(p);
    FcResult r;
    FcPattern *m = FcFontMatch(NULL, p, &r);
    if (m) {
        int32_t f = face_add(m, 0);
        if (f >= 0 && g_faces[f].color) g_emoji = f;
        FcPatternDestroy(m);
    }
    FcPatternDestroy(p);
    return g_emoji;
}

static bool has(int32_t face, uint32_t cp) { return face >= 0 && FT_Get_Char_Index(g_faces[face].ft, cp) != 0; }

static int32_t face_for(int32_t style, uint32_t cp, uint32_t next) {
    Style *s = style_get(style);
    bool emoji = next == 0xFE0F || (cp >= 0x1F1E6 && cp <= 0x1FAFF && next != 0xFE0E);
    if (emoji && has(emoji_face(), cp)) return g_emoji;
    if (has(s->first, cp)) return s->first;
    if (cp > 0x2000 && has(emoji_face(), cp)) return g_emoji;
    for (int32_t i = 0; i < s->miss_n; i++) if (s->miss[i] == (int32_t)cp) return s->first;
    if (!s->rest) {
        FcPattern *p = style_pattern(style);
        FcResult r;
        s->rest = FcFontSort(NULL, p, FcTrue, NULL, &r);
        FcPatternDestroy(p);
        if (!s->rest) s->rest = FcFontSetCreate();
        s->rest_face = malloc(sizeof(int32_t) * (size_t)(s->rest->nfont + 1));
        for (int i = 0; i < s->rest->nfont; i++) s->rest_face[i] = -1;
    }
    for (int i = 0; i < s->rest->nfont; i++) {
        FcCharSet *cs;
        if (FcPatternGetCharSet(s->rest->fonts[i], FC_CHARSET, 0, &cs) != FcResultMatch || !FcCharSetHasChar(cs, cp)) continue;
        if (s->rest_face[i] < 0) s->rest_face[i] = face_add(s->rest->fonts[i], style);
        if (has(s->rest_face[i], cp)) return s->rest_face[i];
    }
    s->miss[s->miss_n < 16 ? s->miss_n++ : (int32_t)(cp & 15)] = (int32_t)cp;
    return s->first;
}

static uint32_t utf8_next(const char *s, int32_t len, int32_t *i) {
    uint8_t b = (uint8_t)s[*i];
    int n = b < 0x80 ? 1 : b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 0;
    if (!n || *i + n > len) { (*i)++; return 0xFFFD; }
    uint32_t cp = n == 1 ? b : b & (0x7Fu >> n);
    for (int k = 1; k < n; k++) cp = cp << 6 | ((uint8_t)s[*i + k] & 0x3F);
    *i += n;
    return cp;
}

static bool joins(uint32_t cp) { // stays with the character before it
    return cp == 0x200C || cp == 0x200D || cp == 0xFE0F || cp == 0xFE0E || (cp >= 0x300 && cp <= 0x36F) || (cp >= 0x1F3FB && cp <= 0x1F3FF) || cp == 0x20E3 || (cp >= 0xE0020 && cp <= 0xE007F);
}

static bool is_arabic_digit_run(const char *s, int32_t start, int32_t end) {
    bool has_digit = false;
    int32_t p = start;
    while (p < end) {
        uint32_t cp = utf8_next(s, end, &p);
        if ((cp >= 0x0660 && cp <= 0x0669) || (cp >= 0x06F0 && cp <= 0x06F9)) {
            has_digit = true;
        } else if (cp == '.' || cp == ',' || cp == '/' || cp == ':' || cp == '-' || cp == 0x066B || cp == 0x066C) {
            continue;
        } else {
            return false;
        }
    }
    return has_digit;
}

int32_t txt_shape(const char *s, int32_t len, float pt, int32_t style, PlatGlyph *out, int32_t cap, float *width) {
    static hb_buffer_t *buf;
    static hb_unicode_funcs_t *uni;
    float x = 0;
    int32_t count = 0;
    plat_lock(&g_mu);
    if (!buf) { buf = hb_buffer_create(); uni = hb_unicode_funcs_get_default(); }
    int32_t i = 0;
    while (i < len) { // one run: the same font and the same script
        int32_t start = i, peek;
        uint32_t cp = utf8_next(s, len, &i);
        peek = i;
        int32_t face = face_for(style, cp, peek < len ? utf8_next(s, len, &peek) : 0);
        hb_script_t script = hb_unicode_script(uni, cp);
        bool after_zwj = false;
        while (i < len) {
            int32_t at = i;
            cp = utf8_next(s, len, &i);
            if (joins(cp) || after_zwj) { after_zwj = cp == 0x200D; continue; }
            hb_script_t sc = hb_unicode_script(uni, cp);
            bool loose = sc == HB_SCRIPT_COMMON || sc == HB_SCRIPT_INHERITED;
            bool was_loose = script == HB_SCRIPT_COMMON || script == HB_SCRIPT_INHERITED;
            peek = i;
            if (face_for(style, cp, peek < len ? utf8_next(s, len, &peek) : 0) != face || (!loose && !was_loose && sc != script)) { i = at; break; }
            if (was_loose) script = sc;
        }
        if (face < 0) continue;
        Face *f = &g_faces[face];
        hb_buffer_clear_contents(buf);
        hb_buffer_add_utf8(buf, s, len, (unsigned)start, i - start);
        hb_buffer_guess_segment_properties(buf);
        if (is_arabic_digit_run(s, start, i)) hb_buffer_set_direction(buf, HB_DIRECTION_LTR);
        static const hb_feature_t tnum = { HB_TAG('t', 'n', 'u', 'm'), 1, 0, (unsigned)-1 };
        hb_shape(f->hb, buf, style == 9 ? &tnum : NULL, style == 9 ? 1 : 0);
        unsigned n;
        hb_glyph_info_t *info = hb_buffer_get_glyph_infos(buf, &n);
        hb_glyph_position_t *pos = hb_buffer_get_glyph_positions(buf, &n);
        float k = pt / f->upem;
        for (unsigned g = 0; g < n; g++) {
            if (out && count < cap) out[count++] = (PlatGlyph){(uint32_t)face, info[g].codepoint, x + (float)pos[g].x_offset * k, (float)pos[g].y_offset * k};
            x += (float)pos[g].x_advance * k;
        }
    }
    plat_unlock(&g_mu);
    *width = x;
    return count;
}

static bool raster_color(Face *f, uint32_t id, float px, PlatBitmap *out) {
    int best = -1;
    for (int i = 0; i < f->ft->num_fixed_sizes; i++) // the smallest strike that is big enough
        if (best < 0 || (f->ft->available_sizes[best].y_ppem < px * 64 && f->ft->available_sizes[i].y_ppem > f->ft->available_sizes[best].y_ppem)) best = i;
    if (best >= 0) FT_Select_Size(f->ft, best);
    else FT_Set_Char_Size(f->ft, 0, (FT_F26Dot6)(px * 64), 72, 72);
    if (FT_Load_Glyph(f->ft, id, FT_LOAD_COLOR | FT_LOAD_RENDER)) return false;
    FT_GlyphSlot g = f->ft->glyph;
    if (g->bitmap.pixel_mode != FT_PIXEL_MODE_BGRA || !g->bitmap.width) return false;
    float k = best >= 0 ? px / ((float)f->ft->available_sizes[best].y_ppem / 64) : 1;
    int32_t w = (int32_t)g->bitmap.width, h = (int32_t)g->bitmap.rows;
    uint8_t *px4 = malloc((size_t)(w * h) * 4);
    for (int32_t y = 0; y < h; y++) for (int32_t x = 0; x < w; x++) { // to straight alpha
        const uint8_t *s = g->bitmap.buffer + y * g->bitmap.pitch + x * 4;
        uint8_t *d = px4 + (y * w + x) * 4;
        int a = s[3];
        for (int c = 0; c < 3; c++) { int v = a ? (s[2 - c] * 255 + a / 2) / a : 0; d[c] = (uint8_t)(v > 255 ? 255 : v); }
        d[3] = (uint8_t)a;
    }
    out->w = (int32_t)ceilf((float)w * k);
    out->h = (int32_t)ceilf((float)h * k);
    out->left = (int32_t)lroundf((float)g->bitmap_left * k);
    out->top = (int32_t)lroundf((float)g->bitmap_top * k);
    out->color = true;
    out->px = out->w == w && out->h == h ? px4 : plat_resize_rgba(px4, w, h, out->w, out->h);
    if (out->px != px4) free(px4);
    return out->px != NULL;
}

bool txt_raster(uint32_t face, uint32_t id, float pt, float scale, int32_t phase, PlatBitmap *out) {
    if (face >= (uint32_t)g_face_n) return false;
    bool ok = false;
    plat_lock(&g_mu);
    Face *f = &g_faces[face];
    float px = pt * scale;
    if (f->color && raster_color(f, id, px, out)) { plat_unlock(&g_mu); return true; }
    FT_Set_Char_Size(f->ft, 0, (FT_F26Dot6)lroundf(px * 64), 72, 72);
    // Light hinting moves stems up and down only, so it agrees with quarter-pixel steps across.
    FT_Int32 flags = FT_LOAD_NO_BITMAP | (scale < 1.5f ? FT_LOAD_TARGET_LIGHT : FT_LOAD_NO_HINTING);
    if (!FT_Load_Glyph(f->ft, id, flags) && f->ft->glyph->format == FT_GLYPH_FORMAT_OUTLINE) {
        FT_Outline *o = &f->ft->glyph->outline;
        if (f->slant) {
            FT_Matrix m = {0x10000, 0x0366A, 0, 0x10000};
            FT_Outline_Transform(o, &m);
        }
        if (f->embolden) FT_Outline_Embolden(o, (FT_Pos)(px * 64 / 28));
        FT_Outline_Translate(o, phase * 16, 0);
        if (!FT_Render_Glyph(f->ft->glyph, FT_RENDER_MODE_NORMAL)) {
            FT_Bitmap *b = &f->ft->glyph->bitmap;
            *out = (PlatBitmap){f->ft->glyph->bitmap_left, f->ft->glyph->bitmap_top, (int32_t)b->width, (int32_t)b->rows, false, NULL};
            ok = b->width && b->rows && b->width < 1024 && b->rows < 1024;
            if (ok) {
                out->px = malloc((size_t)b->width * b->rows);
                for (unsigned y = 0; y < b->rows; y++) memcpy(out->px + y * b->width, b->buffer + (int)y * b->pitch, b->width);
            }
        }
    }
    plat_unlock(&g_mu);
    return ok;
}

float txt_line_height(float pt, int32_t style) {
    plat_lock(&g_mu);
    int32_t f = style_get(style)->first;
    float h = f >= 0 ? (g_faces[f].ascent + g_faces[f].descent) * pt : pt * 1.2f;
    plat_unlock(&g_mu);
    return h;
}

static bool txt_set_style_font(char *dst, size_t dst_cap, int32_t style_idx, const char *family) {
    char next[256] = {0};
    if (family && family[0]) {
        snprintf(next, sizeof(next), "%s", family);
    }
    plat_lock(&g_mu);
    if (strcmp(dst, next) == 0) {
        plat_unlock(&g_mu);
        return false;
    }
    snprintf(dst, dst_cap, "%s", next);
    Style *s = &g_styles[style_idx];
    if (s->rest) { FcFontSetDestroy(s->rest); s->rest = NULL; }
    free(s->rest_face);
    s->rest_face = NULL;
    s->ready = false;
    s->first = -1;
    s->miss_n = 0;
    plat_unlock(&g_mu);
    return true;
}

bool txt_set_terminal_font(const char *family) {
    return txt_set_style_font(g_term_font, sizeof(g_term_font), 10, family);
}

bool txt_set_code_font(const char *family) {
    return txt_set_style_font(g_code_font, sizeof(g_code_font), 3, family);
}

bool txt_set_ui_font(const char *family) {
    char next[256] = {0};
    if (family && family[0]) {
        snprintf(next, sizeof(next), "%s", family);
    }
    plat_lock(&g_mu);
    if (strcmp(g_ui_font_override, next) == 0) {
        plat_unlock(&g_mu);
        return false;
    }
    snprintf(g_ui_font_override, sizeof(g_ui_font_override), "%s", next);
    static const int32_t ui_styles[] = {0, 1, 2, 4, 5, 8, 9, 11};
    for (size_t i = 0; i < sizeof(ui_styles) / sizeof(ui_styles[0]); i++) {
        Style *s = &g_styles[ui_styles[i]];
        if (s->rest) { FcFontSetDestroy(s->rest); s->rest = NULL; }
        free(s->rest_face);
        s->rest_face = NULL;
        s->ready = false;
        s->first = -1;
        s->miss_n = 0;
    }
    plat_unlock(&g_mu);
    return true;
}

typedef struct { char *name; bool mono; } FtFontItem;

static int ft_font_cmp(const void *a, const void *b) {
    return strcasecmp(((const FtFontItem *)a)->name, ((const FtFontItem *)b)->name);
}

static bool ft_name_looks_terminal(const char *s) {
    static const char *const hints[] = {
        "mono", "nerd", " nf", "powerline", "meslo", "hack", "iosevka", "fira",
        "code", "console", "term", "fixed", "courier", "cascadia", "caskaydia",
        "berkeley", "pragmata", "inconsolata", "input", "maple", "victor", "jetbrains"
    };
    char lo[256];
    size_t n = strlen(s);
    if (n >= sizeof(lo)) n = sizeof(lo) - 1;
    for (size_t i = 0; i < n; i++) lo[i] = (char)((s[i] >= 'A' && s[i] <= 'Z') ? s[i] + 32 : s[i]);
    lo[n] = '\0';
    for (size_t i = 0; i < sizeof(hints) / sizeof(hints[0]); i++) {
        if (strstr(lo, hints[i])) return true;
    }
    return false;
}

int32_t txt_list_fonts(char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    plat_lock(&g_mu);
    start();
    FcPattern *pat = FcPatternCreate();
    FcPatternAddBool(pat, FC_SCALABLE, FcTrue);
    FcObjectSet *os = FcObjectSetBuild(FC_FAMILY, FC_SPACING, (char *)0);
    FcFontSet *fs = FcFontList(NULL, pat, os);
    FcObjectSetDestroy(os);
    FcPatternDestroy(pat);
    FtFontItem *items = NULL;
    int32_t count = 0, alloc_cap = 0;
    if (fs) {
        for (int i = 0; i < fs->nfont; i++) {
            FcChar8 *fam = NULL;
            if (FcPatternGetString(fs->fonts[i], FC_FAMILY, 0, &fam) != FcResultMatch || !fam || !fam[0]) continue;
            int spacing = FC_PROPORTIONAL;
            FcPatternGetInteger(fs->fonts[i], FC_SPACING, 0, &spacing);
            bool mono = (spacing >= FC_DUAL) || ft_name_looks_terminal((const char *)fam);
            int32_t found = -1;
            for (int32_t j = 0; j < count; j++) {
                if (strcmp(items[j].name, (const char *)fam) == 0) { found = j; break; }
            }
            if (found >= 0) {
                if (mono) items[found].mono = true;
            } else {
                if (count >= alloc_cap) {
                    alloc_cap = alloc_cap ? alloc_cap * 2 : 128;
                    items = realloc(items, sizeof(FtFontItem) * (size_t)alloc_cap);
                }
                items[count++] = (FtFontItem){ strdup((const char *)fam), mono };
            }
        }
        FcFontSetDestroy(fs);
    }
    plat_unlock(&g_mu);
    if (count > 1) qsort(items, (size_t)count, sizeof(FtFontItem), ft_font_cmp);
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
    out_buf[pos] = '\0';
    return pos;
}

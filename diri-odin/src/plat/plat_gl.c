// The Linux window's pixels: EGL and OpenGL ES 3, one instanced draw a frame.
// GL rather than Vulkan: one draw call gains nothing from it, and GL is on every desktop.

#include "plat.h"
#include "plat_blur.h"
#include "plat_surprise.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "quad_shader_src.h" // build_linux.sh makes them from the .shader files: k_quad_shader, k_blur_shader, k_surprise_shader
#include "blur_shader_src.h"
#include "surprise_shader_src.h"

void *plat_native_display(int32_t *platform); // plat_linux.c: the X display, or NULL for none

static EGLDisplay g_dpy = EGL_NO_DISPLAY;
static EGLContext g_ctx;
static EGLSurface g_surf = EGL_NO_SURFACE;
static EGLConfig g_cfg;
static GLuint g_prog, g_vao, g_vbo, g_tex[2], g_fbo, g_rbo;
static GLint g_u_view, g_u_cut, g_u_origin;
// g_prog is one of these. The OS skins' kinds (33 to 37) are most of the shader, and llvmpipe keeps
// megabytes for each program it builds, so they get their own one, built the first frame that has one.
typedef struct { GLuint prog; GLint view, cut, origin; } QuadProg;
static QuadProg g_plain, g_skins, g_media; // g_media: with a video or a full-size picture (kinds 12 and 14)
static bool g_skins_failed, g_media_failed;
static struct { GLuint tex; int32_t w, h; } g_pic[2]; // gfx_picture
#define PIC_UNIT 4 // the blur has 2 and 3
static uint64_t g_puts;  // writes to the textures so far
static bool g_software;  // Mesa draws on the processor
static int32_t g_img_size;
static bool g_has_age;
static PFNEGLSWAPBUFFERSWITHDAMAGEKHRPROC g_swap_part;
static int32_t g_fbo_w, g_fbo_h;
static bool g_current;
double g_gfx_min_frame_ms; // a software driver never waits for the screen, so the loop does

int32_t plat_gl_visual(void) {
    EGLint v = 0;
    eglGetConfigAttrib(g_dpy, g_cfg, EGL_NATIVE_VISUAL_ID, &v);
    return v;
}

static GLuint shader(GLenum kind, const char *head, const char *body) {
    GLuint s = glCreateShader(kind);
    const char *src[2] = {head, body};
    glShaderSource(s, 2, src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048];
        glGetShaderInfoLog(s, sizeof log, NULL, log);
        fprintf(stderr, "diri: shader: %s\n", log);
    }
    return s;
}

static GLuint program(const char *vs, const char *fs, const char *body) { // 0: it doesn't work here
    GLuint p = glCreateProgram(), v = shader(GL_VERTEX_SHADER, vs, body), f = shader(GL_FRAGMENT_SHADER, fs, body);
    glAttachShader(p, v);
    glAttachShader(p, f);
    glLinkProgram(p);
    glDeleteShader(v);
    glDeleteShader(f);
    GLint ok = 0;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (ok) return p;
    char log[2048];
    glGetProgramInfoLog(p, sizeof log, NULL, log);
    fprintf(stderr, "diri: shader link: %s\n", log);
    glDeleteProgram(p);
    return 0;
}

static bool quad_prog(QuadProg *q, const char *fs_head) {
    GLuint p = program("#version 300 es\n#define VERTEX\n", fs_head, k_quad_shader);
    if (!p) return false;
    glUseProgram(p);
    *q = (QuadProg){p, glGetUniformLocation(p, "u_view"), glGetUniformLocation(p, "u_cut"), glGetUniformLocation(p, "u_origin")};
    glUniform1i(glGetUniformLocation(p, "atlas"), 0);
    glUniform1i(glGetUniformLocation(p, "images"), 1);
    glUniform1i(glGetUniformLocation(p, "video"), PIC_UNIT + GFX_VIDEO);
    glUniform1i(glGetUniformLocation(p, "whole"), PIC_UNIT + GFX_WHOLE);
    return true;
}

static void use_quad_prog(const QuadProg *q) {
    g_prog = q->prog;
    g_u_view = q->view;
    g_u_cut = q->cut;
    g_u_origin = q->origin;
    glUseProgram(g_prog);
}

// The program for these quads: the skins' one only when one of them needs it.
static void pick_quad_prog(const DiriQuad *q, int32_t n) {
    bool skin = false, media = false;
    for (int32_t i = 0; i < n && !skin; i++) {
        skin = q[i].kind > 32.5f && q[i].kind < 37.5f;
        media |= q[i].kind == 12 || q[i].kind == 14;
    }
    if (skin && !g_skins.prog && !g_skins_failed) g_skins_failed = !quad_prog(&g_skins, "#version 300 es\n#define HAS_SKINS\n#define HAS_MEDIA\n");
    if (media && !skin && !g_media.prog && !g_media_failed) g_media_failed = !quad_prog(&g_media, "#version 300 es\n#define HAS_MEDIA\n");
    const QuadProg *want = skin && g_skins.prog ? &g_skins : media && g_media.prog ? &g_media : &g_plain;
    if (want->prog != g_prog) use_quad_prog(want);
}

static bool display_open(void) {
    int32_t platform = 0;
    void *native = plat_native_display(&platform);
    txt_warm();
    PFNEGLGETPLATFORMDISPLAYEXTPROC get = (PFNEGLGETPLATFORMDISPLAYEXTPROC)(void *)eglGetProcAddress("eglGetPlatformDisplayEXT");
    if (!get) return false;
    g_dpy = native ? get((EGLenum)platform, native, NULL) : get(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    EGLint major, minor;
    return g_dpy != EGL_NO_DISPLAY && eglInitialize(g_dpy, &major, &minor);
}

static GLuint texture(int i, GLsizei size) { // bound to its unit
    GLuint t;
    glGenTextures(1, &t);
    glActiveTexture(GL_TEXTURE0 + (GLenum)i);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexStorage2D(GL_TEXTURE_2D, 1, i ? GL_RGBA8 : GL_R8, size, size);
    GLint f = i ? GL_LINEAR : GL_NEAREST;
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, f);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, f);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    return t;
}

bool gfx_images(int32_t size) {
    if (!g_current) return false;
    g_puts++;
    GLuint old = g_tex[1], from = 0;
    g_tex[1] = texture(1, size);
    if (old) {
        glGenFramebuffers(1, &from);
        glBindFramebuffer(GL_FRAMEBUFFER, from);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, old, 0);
        glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 0, 0, g_img_size, g_img_size);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &from);
        glDeleteTextures(1, &old);
    }
    g_img_size = size;
    return true;
}

bool gfx_staged(void) { return false; } // the device is made before anything is laid out

static void quads_from(int32_t first) { // the next draw's quads start here (ES 3.0 has no base instance)
    for (GLuint i = 0; i < 7; i++) glVertexAttribPointer(i, 4, GL_FLOAT, GL_FALSE, sizeof(DiriQuad), (void *)((uintptr_t)first * sizeof(DiriQuad) + i * 16));
}

bool gfx_init(void) {
    if (g_prog) return true;
    if (!display_open()) return false;
    eglBindAPI(EGL_OPENGL_ES_API);
    int32_t platform = 0;
    bool window = plat_native_display(&platform) != NULL;
    const EGLint want[] = {
        EGL_SURFACE_TYPE, window ? EGL_WINDOW_BIT : 0, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 0, EGL_DEPTH_SIZE, 0, EGL_NONE,
    };
    EGLConfig cfgs[64];
    EGLint n = 0;
    if (!eglChooseConfig(g_dpy, want, cfgs, 64, &n) || n < 1) return false;
    g_cfg = cfgs[0];
    for (EGLint i = 0; i < n; i++) { // an opaque window when there is one to have
        EGLint a = 8;
        eglGetConfigAttrib(g_dpy, cfgs[i], EGL_ALPHA_SIZE, &a);
        if (a == 0) { g_cfg = cfgs[i]; break; }
    }
    const EGLint attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    g_ctx = eglCreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, attrs);
    if (g_ctx == EGL_NO_CONTEXT || !eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, g_ctx)) return false;
    g_current = true;

    const char *name = (const char *)glGetString(GL_RENDERER);
    g_software = name && (strstr(name, "llvmpipe") || strstr(name, "softpipe"));

    if (!quad_prog(&g_plain, "#version 300 es\n")) return false;
    use_quad_prog(&g_plain);

    glGenVertexArrays(1, &g_vao);
    glBindVertexArray(g_vao);
    glGenBuffers(1, &g_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    for (GLuint i = 0; i < 7; i++) {
        glEnableVertexAttribArray(i);
        glVertexAttribDivisor(i, 1);
    }
    quads_from(0);

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    g_tex[0] = texture(0, PLAT_ATLAS); // the images' texture comes with the first image
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    return true;
}

bool gfx_attach(void *window) {
    g_surf = eglCreateWindowSurface(g_dpy, g_cfg, *(EGLNativeWindowType *)window, NULL);
    if (g_surf == EGL_NO_SURFACE || !eglMakeCurrent(g_dpy, g_surf, g_surf, g_ctx)) return false;
    eglSwapInterval(g_dpy, 1);
    const char *ext = eglQueryString(g_dpy, EGL_EXTENSIONS);
    g_has_age = ext && strstr(ext, "EGL_EXT_buffer_age");
    if (ext && strstr(ext, "EGL_KHR_swap_buffers_with_damage")) g_swap_part = (PFNEGLSWAPBUFFERSWITHDAMAGEKHRPROC)(void *)eglGetProcAddress("eglSwapBuffersWithDamageKHR");
    else if (ext && strstr(ext, "EGL_EXT_swap_buffers_with_damage")) g_swap_part = (PFNEGLSWAPBUFFERSWITHDAMAGEKHRPROC)(void *)eglGetProcAddress("eglSwapBuffersWithDamageEXT");
    if (g_software) g_gfx_min_frame_ms = 16;
    return true;
}

void gfx_upload(int32_t tex, int32_t x, int32_t y, int32_t w, int32_t h, const void *px) {
    if (!g_current) return;
    g_puts++;
    void *zero = px ? NULL : calloc((size_t)w * (size_t)h, tex ? 4 : 1);
    glActiveTexture(GL_TEXTURE0 + (GLenum)tex);
    glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, w, h, tex ? GL_RGBA : GL_RED, GL_UNSIGNED_BYTE, px ? px : zero);
    free(zero);
}

// With smaller copies of itself: a frame of 1920 pixels is drawn 440 wide in a reply.
bool gfx_picture(int32_t which, int32_t w, int32_t h, const uint8_t *px) {
    if (!g_current) return false;
    g_puts++;
    if (g_pic[which].tex && (!px || g_pic[which].w != w || g_pic[which].h != h)) {
        glDeleteTextures(1, &g_pic[which].tex);
        g_pic[which].tex = 0;
    }
    if (!px) return true;
    glActiveTexture(GL_TEXTURE0 + PIC_UNIT + (GLenum)which);
    if (!g_pic[which].tex) {
        GLint most = 2048;
        glGetIntegerv(GL_MAX_TEXTURE_SIZE, &most);
        if (w < 1 || h < 1 || w > most || h > most) return false;
        GLsizei levels = 1;
        while ((w > h ? w : h) >> levels) levels++;
        glGenTextures(1, &g_pic[which].tex);
        glBindTexture(GL_TEXTURE_2D, g_pic[which].tex);
        glTexStorage2D(GL_TEXTURE_2D, levels, GL_RGBA8, w, h);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        g_pic[which].w = w;
        g_pic[which].h = h;
    }
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, px);
    glGenerateMipmap(GL_TEXTURE_2D);
    return true;
}

// ── Blur (plat_blur.h) ───────────────────────────────────────────────────────

typedef struct { GLuint tex, fbo; int32_t w, h; } Pic;
static struct { GLuint down, axis, comp; GLint down_u, axis_u, comp_u; bool tried; } g_bp;
static Pic g_blur_a[DIRI_COMPOSER_BLUR_MAX], g_blur_h[DIRI_COMPOSER_BLUR_MAX], g_blur_tmp;
static BlurSlot g_blur_slot[DIRI_COMPOSER_BLUR_MAX];
static GLenum g_blur_fmt = GL_RGBA16F; // 8 bits shows steps in a wide, dark blur; but ES 3.0 need not draw to 16
static float g_view[4];

bool gfx_blurs(void) { return g_current && !g_software; }

static void pic_drop(Pic *p) {
    if (p->tex) { glDeleteTextures(1, &p->tex); glDeleteFramebuffers(1, &p->fbo); }
    *p = (Pic){0};
}
static bool pic_make(Pic *p, GLenum fmt, int32_t w, int32_t h) {
    if (p->tex && p->w == w && p->h == h) return true;
    pic_drop(p);
    glGenTextures(1, &p->tex);
    glGenFramebuffers(1, &p->fbo);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, p->tex);
    glTexStorage2D(GL_TEXTURE_2D, 1, fmt, w, h);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindFramebuffer(GL_FRAMEBUFFER, p->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, p->tex, 0);
    p->w = w;
    p->h = h;
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) return true;
    pic_drop(p);
    return false;
}
static bool pic_soft(Pic *p, int32_t w, int32_t h) {
    if (pic_make(p, g_blur_fmt, w, h)) return true;
    if (g_blur_fmt == GL_RGBA8) return false;
    g_blur_fmt = GL_RGBA8;
    return pic_make(p, g_blur_fmt, w, h);
}
static void slot_drop(int32_t i) {
    pic_drop(&g_blur_a[i]);
    pic_drop(&g_blur_h[i]);
    g_blur_slot[i].ok = false;
}
void gfx_blur_drop(void) {
    if (!g_current) return;
    for (int32_t i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) slot_drop(i);
    pic_drop(&g_blur_tmp);
}
int32_t gfx_blur_bytes(void) {
    int32_t deep = g_blur_fmt == GL_RGBA8 ? 4 : 8, n = g_blur_tmp.w * g_blur_tmp.h * deep;
    for (int32_t i = 0; i < DIRI_COMPOSER_BLUR_MAX; i++) n += g_blur_a[i].w * g_blur_a[i].h * 4 + g_blur_h[i].w * g_blur_h[i].h * deep;
    return n;
}

static bool blur_programs(void) {
    if (!g_bp.tried) {
        g_bp.tried = true;
        const char *vs = "#version 300 es\n#define VERTEX\n";
        g_bp.down = program(vs, "#version 300 es\n#define DOWN\n", k_blur_shader);
        g_bp.axis = program(vs, "#version 300 es\n#define AXIS\n", k_blur_shader);
        g_bp.comp = program(vs, "#version 300 es\n#define COMP\n", k_blur_shader);
        GLuint all[3] = {g_bp.down, g_bp.axis, g_bp.comp};
        for (int i = 0; i < 3; i++) {
            if (!all[i]) continue;
            glUseProgram(all[i]);
            glUniform1i(glGetUniformLocation(all[i], "sharp"), 2);
            glUniform1i(glGetUniformLocation(all[i], "soft"), 3);
        }
        g_bp.down_u = glGetUniformLocation(g_bp.down, "u");
        g_bp.axis_u = glGetUniformLocation(g_bp.axis, "u");
        g_bp.comp_u = glGetUniformLocation(g_bp.comp, "u");
        glUseProgram(g_prog);
    }
    return g_bp.down && g_bp.axis && g_bp.comp;
}

static void blur_into(const Pic *to, int32_t w, int32_t h, GLuint prog, GLint at, const BlurUniforms *u, const Pic *from) {
    glBindFramebuffer(GL_FRAMEBUFFER, to->fbo);
    glViewport(0, to->h - h, w, h);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(prog);
    glUniform4fv(at, 6, u->u[0]);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, from->tex);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

// The regions' pictures, for the quads in g_vbo. Leaves the program and the quads' start as they were.
static void blur_pictures(const DiriQuad *q, int32_t n) {
    for (int32_t i = g_blur_n; i < DIRI_COMPOSER_BLUR_MAX; i++) slot_drop(i);
    if (!g_blur_n || !blur_programs()) return;
    for (int32_t i = 0; i < g_blur_n; i++) {
        const DiriComposerBlurRegion *r = &g_blur[i];
        BlurSlot *s = &g_blur_slot[i];
        int32_t w, h;
        if (!blur_size(r, n, &w, &h)) { s->ok = false; continue; }
        uint64_t hash = blur_hash(r, q, g_puts);
        if (s->ok && s->hash == hash && s->w == w && s->h == h) continue;
        int32_t hw = w / 2, hh = h / 2, tw = g_blur_tmp.w > hw ? g_blur_tmp.w : hw, th = g_blur_tmp.h > hh ? g_blur_tmp.h : hh;
        s->ok = pic_soft(&g_blur_h[i], hw, hh) && pic_soft(&g_blur_tmp, tw, th) && pic_make(&g_blur_a[i], GL_RGBA8, w, h);
        if (!s->ok) continue;
        s->hash = hash;
        s->w = w;
        s->h = h;

        glBindFramebuffer(GL_FRAMEBUFFER, g_blur_a[i].fbo);
        glViewport(0, 0, w, h);
        glClearColor(0, 0, 0, 0);
        glClear(GL_COLOR_BUFFER_BIT);
        int32_t uw = (int32_t)ceilf(r->strip[2]), uh = (int32_t)ceilf(r->strip[3]), from = blur_from(r);
        glEnable(GL_SCISSOR_TEST);
        glScissor(BLUR_RIM, h - BLUR_RIM - uh, uw, uh);
        float u[12];
        blur_quads_view(r, s, g_view[3], u);
        glUseProgram(g_prog);
        glUniform4fv(g_u_view, 1, u);
        glUniform4fv(g_u_cut, 1, u + 4);
        glUniform4fv(g_u_origin, 1, u + 8);
        quads_from(from);
        glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, r->q1 - from);
        glDisable(GL_SCISSOR_TEST);

        BlurUniforms b = blur_down(s);
        blur_into(&g_blur_h[i], hw, hh, g_bp.down, g_bp.down_u, &b, &g_blur_a[i]);
        b = blur_axis(r, s, false, tw, th);
        blur_into(&g_blur_tmp, hw, hh, g_bp.axis, g_bp.axis_u, &b, &g_blur_h[i]);
        b = blur_axis(r, s, true, tw, th);
        blur_into(&g_blur_h[i], hw, hh, g_bp.axis, g_bp.axis_u, &b, &g_blur_tmp);
    }
    glUseProgram(g_prog);
    quads_from(0);
}

// ── The surprises (plat_surprise.h) ──────────────────────────────────────────

typedef struct { GLuint prog; GLint u_c, d_k, d_x; } SurProg;
typedef struct { GLuint tex, fbo; int32_t w, h; } SurPic;
enum { SUR_UNIT = 6, SUR_VOL_UNIT = SUR_UNIT + SUR_PICS, SUR_INST_UNIT }; // after gfx_picture's
static SurProg g_sur_prog[SUR_PROG_N];
static SurPic g_sur_pic[SUR_PICS];
static GLuint g_sur_vol, g_sur_rows, g_sur_vao;
static int32_t g_sur_rows_h;
// Its programs are built on a thread of their own, in a context that shares with the window's, while the
// message is being typed.
static struct { pthread_t th; EGLContext ctx; int32_t list[SUR_PROG_N], n; bool on; atomic_int done; } g_sur_make; // done: 1 there, -1 not here

static const char *const k_sur_names[SUR_PROG_N][2] = {
#define SUR_ONE_NAME(v, f) {#v, #f},
    SUR_PROGS(SUR_ONE_NAME)
};

static bool sur_program(SurProg *p, int32_t which) {
    char vs[96], fs[96];
    snprintf(vs, sizeof vs, "#version 300 es\n#define VERTEX\n#define MAIN %s\n", k_sur_names[which][0]);
    snprintf(fs, sizeof fs, "#version 300 es\n#define MAIN %s\n", k_sur_names[which][1]);
    GLuint g = program(vs, fs, k_surprise_shader);
    if (!g) return false;
    *p = (SurProg){g, glGetUniformLocation(g, "u_c"), glGetUniformLocation(g, "d_k"), glGetUniformLocation(g, "d_x")};
    static const struct { const char *name; GLint unit; } at[] = {
        {"box_t", SUR_UNIT + SUR_BOX}, {"note_t", SUR_UNIT + SUR_NOTE}, {"word_t", SUR_UNIT + SUR_WORDS}, {"low_t", SUR_UNIT + SUR_LOW0},
        {"leaf_t", SUR_UNIT + SUR_LEAF}, {"vol", SUR_VOL_UNIT}, {"inst", SUR_INST_UNIT},
    };
    glUseProgram(g);
    for (size_t i = 0; i < sizeof at / sizeof at[0]; i++) glUniform1i(glGetUniformLocation(g, at[i].name), at[i].unit);
    return true;
}

static void *sur_make(void *arg) {
    (void)arg;
    bool ok = eglBindAPI(EGL_OPENGL_ES_API) && eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, g_sur_make.ctx);
    if (ok) {
        GLuint t, f; // a small draw with each: some drivers finish a program only then
        glGenTextures(1, &t);
        glBindTexture(GL_TEXTURE_2D, t);
        glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 4, 4);
        glGenFramebuffers(1, &f);
        glBindFramebuffer(GL_FRAMEBUFFER, f);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
        glViewport(0, 0, 4, 4);
        glEnable(GL_BLEND);
        glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        for (int32_t i = 0; i < g_sur_make.n && ok; i++) {
            ok = sur_program(&g_sur_prog[g_sur_make.list[i]], g_sur_make.list[i]);
            if (ok) glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, 1);
        }
        glDeleteFramebuffers(1, &f);
        glDeleteTextures(1, &t);
        glFinish(); // the window's context sees them whole
        eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    }
    eglReleaseThread();
    atomic_store(&g_sur_make.done, ok ? 1 : -1);
    return NULL;
}

bool diri_os_surprise_can(void) { // in software only when asked for
    static int8_t soft = -1;
    if (soft < 0) { const char *e = getenv("DIRI_SURPRISE"); soft = e && *e; }
    return !g_software || soft;
}
void diri_os_surprise_prepare(const int32_t *progs, int32_t n) { // every frame while one is next
    if (g_sur_make.on || !g_current || !diri_os_surprise_can() || n <= 0 || n > SUR_PROG_N) return;
    for (int32_t i = 0; i < n; i++) if (progs[i] < 0 || progs[i] >= SUR_PROG_N) return;
    memcpy(g_sur_make.list, progs, sizeof(int32_t) * (size_t)n);
    g_sur_make.n = n;
    atomic_store(&g_sur_make.done, 0);
    const EGLint attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    g_sur_make.ctx = eglCreateContext(g_dpy, g_cfg, g_ctx, attrs);
    g_sur_make.on = true; // also when it can't be: not tried again on the next frame
    if (g_sur_make.ctx == EGL_NO_CONTEXT || pthread_create(&g_sur_make.th, NULL, sur_make, NULL) != 0) {
        if (g_sur_make.ctx != EGL_NO_CONTEXT) eglDestroyContext(g_dpy, g_sur_make.ctx);
        g_sur_make.ctx = EGL_NO_CONTEXT;
        atomic_store(&g_sur_make.done, -1);
    }
}

static void sur_join(void) { // waits for the thread, once
    if (g_sur_make.ctx == EGL_NO_CONTEXT) return;
    pthread_join(g_sur_make.th, NULL);
    eglDestroyContext(g_dpy, g_sur_make.ctx);
    g_sur_make.ctx = EGL_NO_CONTEXT;
}

bool diri_os_surprise_ready(void) {
    if (!g_sur_make.on || atomic_load(&g_sur_make.done) == 0) return false;
    sur_join();
    return atomic_load(&g_sur_make.done) == 1;
}

static void sur_pic_drop(SurPic *p) {
    if (p->tex) { glDeleteTextures(1, &p->tex); glDeleteFramebuffers(1, &p->fbo); }
    *p = (SurPic){0};
}

void diri_os_surprise_frame(const DiriSurFrame *f) {
    g_sur_on = f && diri_os_surprise_ready() && sur_keep(f);
    if (f) return;
    sur_forget();
    if (!g_sur_make.on) return;
    sur_join();
    for (int32_t i = 0; i < SUR_PROG_N; i++) if (g_sur_prog[i].prog) glDeleteProgram(g_sur_prog[i].prog);
    memset(g_sur_prog, 0, sizeof g_sur_prog);
    for (int32_t i = 0; i < SUR_PICS; i++) sur_pic_drop(&g_sur_pic[i]);
    if (g_sur_vol) glDeleteTextures(1, &g_sur_vol);
    if (g_sur_rows) glDeleteTextures(1, &g_sur_rows);
    if (g_sur_vao) glDeleteVertexArrays(1, &g_sur_vao);
    g_sur_vol = g_sur_rows = g_sur_vao = 0;
    g_sur_rows_h = 0;
    g_sur_make.on = false;
}

int32_t diri_os_surprise_bytes(void) {
    int32_t n = (g_sur_vol ? SUR_VOL * SUR_VOL * SUR_VOL : 0) + g_sur_rows_h * 1024 * 16;
    for (int32_t i = 0; i < SUR_PICS; i++) n += g_sur_pic[i].w * g_sur_pic[i].h * 4 * (i == SUR_LOW0 || i == SUR_LOW1 ? 3 : 4) / 3;
    for (int32_t i = 0; i < SUR_PROG_N; i++) n += g_sur_make.ctx == EGL_NO_CONTEXT && g_sur_prog[i].prog; // a program alone still counts as something held
    return n;
}

static int32_t sur_levels(int32_t w, int32_t h) { int32_t n = 1; while ((w > h ? w : h) >> n) n++; return n; }
static bool sur_pic(int32_t which, int32_t w, int32_t h, bool mips) { // bound to its unit
    SurPic *p = &g_sur_pic[which];
    glActiveTexture(GL_TEXTURE0 + SUR_UNIT + (GLenum)which);
    if (p->tex && p->w == w && p->h == h) { glBindTexture(GL_TEXTURE_2D, p->tex); return true; }
    sur_pic_drop(p);
    glGenTextures(1, &p->tex);
    glBindTexture(GL_TEXTURE_2D, p->tex);
    glTexStorage2D(GL_TEXTURE_2D, mips ? sur_levels(w, h) : 1, GL_RGBA8, w, h);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, mips ? GL_LINEAR_MIPMAP_LINEAR : GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glGenFramebuffers(1, &p->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, p->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, p->tex, 0);
    p->w = w;
    p->h = h;
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) return true;
    sur_pic_drop(p);
    return false;
}
static void sur_into(int32_t which) {
    glBindFramebuffer(GL_FRAMEBUFFER, g_sur_pic[which].fbo);
    glViewport(0, 0, g_sur_pic[which].w, g_sur_pic[which].h);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
}
static void sur_unit(int32_t unit, GLuint tex) {
    glActiveTexture(GL_TEXTURE0 + (GLenum)unit);
    glBindTexture(GL_TEXTURE_2D, tex);
}

static void sur_program_on(const SurProg *p, const float *common, const float k[32], int32_t first, int32_t th) {
    glUseProgram(p->prog);
    glUniform4fv(p->u_c, DIRI_SUR_COMMON_FLOATS / 4, common);
    if (k) glUniform4fv(p->d_k, 8, k);
    glUniform4f(p->d_x, (float)(first / 4), (float)th, 0, 0);
}
// One layer's draws, into a target th high. Leaves the quads' program and vertices on.
static void sur_draws(int32_t layer, const float *common, int32_t th) {
    glBindVertexArray(g_sur_vao);
    for (int32_t i = 0; i < SUR_PICS; i++) { // never one that is being drawn to
        bool there = g_sur_pic[i].tex && !(layer >= 2 && (i == SUR_LOW0 || i == SUR_LOW1));
        sur_unit(SUR_UNIT + i, g_sur_pic[there ? i : SUR_BOX].tex);
    }
    for (int32_t i = 0; i < g_sur.draw_n; i++) {
        const DiriSurDraw *d = &g_sur.draws[i];
        if (d->layer != layer || d->prog < 0 || d->prog >= SUR_PROG_N || !g_sur_prog[d->prog].prog || d->count <= 0) continue;
        const SurPic *low = &g_sur_pic[SUR_LOW0 + (d->low & 1)];
        if (layer < 2) sur_unit(SUR_UNIT + SUR_LOW0, low->tex ? low->tex : g_sur_pic[SUR_BOX].tex);
        sur_program_on(&g_sur_prog[d->prog], common, d->k, d->first, th);
        glDrawArraysInstanced(d->strip ? GL_TRIANGLE_STRIP : GL_TRIANGLES, 0, d->verts, d->count);
    }
    glBindVertexArray(g_vao);
    glUseProgram(g_prog);
}

// The pictures this frame's draws read, from the quads in g_vbo. False: the frame is drawn as if there were
// no surprise.
static bool sur_pictures(int32_t n, float scale) {
    if (!g_sur_on || !sur_whole(n)) return false;
    if (!g_sur_vao) glGenVertexArrays(1, &g_sur_vao);
    if (!g_sur_vol) {
        uint8_t *px = sur_noise();
        if (!px) return false;
        glGenTextures(1, &g_sur_vol);
        glActiveTexture(GL_TEXTURE0 + SUR_VOL_UNIT);
        glBindTexture(GL_TEXTURE_3D, g_sur_vol);
        glTexStorage3D(GL_TEXTURE_3D, 1, GL_R8, SUR_VOL, SUR_VOL, SUR_VOL);
        glTexSubImage3D(GL_TEXTURE_3D, 0, 0, 0, 0, SUR_VOL, SUR_VOL, SUR_VOL, GL_RED, GL_UNSIGNED_BYTE, px);
        free(px);
        glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        const GLenum wrap[3] = {GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T, GL_TEXTURE_WRAP_R};
        for (int i = 0; i < 3; i++) glTexParameteri(GL_TEXTURE_3D, wrap[i], GL_REPEAT);
    }
    int32_t at = g_sur.inst_n / 4, rows = at / 1024, left = at % 1024, high = rows + (left > 0);
    glActiveTexture(GL_TEXTURE0 + SUR_INST_UNIT);
    if (!g_sur_rows || high > g_sur_rows_h) {
        if (g_sur_rows) glDeleteTextures(1, &g_sur_rows);
        g_sur_rows_h = high < 1 ? 1 : high;
        glGenTextures(1, &g_sur_rows);
        glBindTexture(GL_TEXTURE_2D, g_sur_rows);
        glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA32F, 1024, g_sur_rows_h);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    } else glBindTexture(GL_TEXTURE_2D, g_sur_rows);
    if (rows) glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 1024, rows, GL_RGBA, GL_FLOAT, g_sur.inst);
    if (left) glTexSubImage2D(GL_TEXTURE_2D, 0, 0, rows, left, 1, GL_RGBA, GL_FLOAT, g_sur.inst + (size_t)rows * 4096);

    for (int32_t i = SUR_BOX; i <= SUR_WORDS; i++) {
        const float *r;
        int32_t q0, q1;
        sur_shot(i, &r, &q0, &q1);
        if (!sur_pic(i, sur_px(r[2] * scale), sur_px(r[3] * scale), true)) return false;
        sur_into(i);
        float u[12];
        sur_quads_view(r, scale, g_view[3], u);
        glUniform4fv(g_u_view, 1, u);
        glUniform4fv(g_u_cut, 1, u + 4);
        glUniform4fv(g_u_origin, 1, u + 8);
        quads_from(q0);
        if (q1 > q0) glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, q1 - q0);
        glActiveTexture(GL_TEXTURE0 + SUR_UNIT + (GLenum)i);
        glGenerateMipmap(GL_TEXTURE_2D);
    }
    quads_from(0);
    if (g_sur_prog[SUR_PRESS].prog && !g_sur_pressed) {
        if (!sur_pic(SUR_LEAF, SUR_LEAF_W, SUR_LEAF_H, true)) return false;
        sur_into(SUR_LEAF);
        glDisable(GL_BLEND);
        glBindVertexArray(g_sur_vao);
        sur_program_on(&g_sur_prog[SUR_PRESS], g_sur.common, NULL, 0, SUR_LEAF_H);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glBindVertexArray(g_vao);
        glUseProgram(g_prog);
        glEnable(GL_BLEND);
        glActiveTexture(GL_TEXTURE0 + SUR_UNIT + SUR_LEAF);
        glGenerateMipmap(GL_TEXTURE_2D);
        g_sur_pressed = true;
    }
    for (int32_t k = 0; k < 2; k++) {
        if (!sur_has_layer(2 + k)) continue;
        float common[DIRI_SUR_COMMON_FLOATS], s = scale * SUR_LOW;
        memcpy(common, g_sur.common, sizeof common);
        common[32] = s; // u_dpr
        if (!sur_pic(SUR_LOW0 + k, (int32_t)ceilf(common[28] * s), (int32_t)ceilf(common[29] * s), false)) return false;
        sur_into(SUR_LOW0 + k);
        sur_draws(2 + k, common, g_sur_pic[SUR_LOW0 + k].h);
    }
    return true;
}

static bool g_sur_drawing, g_sur_done[2]; // the window's frame has one
static int32_t g_sur_th;
static void sur_run(int32_t from, int32_t to) {
    quads_from(from);
    glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, to - from);
}
static void sur_layer(int32_t i) { sur_draws(i, g_sur.common, g_sur_th); }

static void blur_span(int32_t from, int32_t to, const float cut[4]) {
    glUniform4fv(g_u_cut, 1, cut);
    if (g_sur_drawing) sur_walk(from, to, g_sur_done, sur_run, sur_layer);
    else sur_run(from, to);
}
static void blur_over(int32_t i) {
    if (!g_blur_slot[i].ok) return;
    BlurUniforms b = blur_comp(&g_blur[i], &g_blur_slot[i], g_view[0], g_view[1]);
    glUseProgram(g_bp.comp);
    glUniform4fv(g_bp.comp_u, 6, b.u[0]);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, g_blur_a[i].tex);
    glActiveTexture(GL_TEXTURE3);
    glBindTexture(GL_TEXTURE_2D, g_blur_h[i].tex);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glUseProgram(g_prog);
}

// part: only there (GL's y, from the bottom), and the rest stays as it was; NULL: everywhere.
static void draw(GLuint to, const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const EGLint part[4]) {
    float view[4] = {lw, lh, scale, g_img_size ? (float)PLAT_IMG_ATLAS / (float)g_img_size : 1};
    memcpy(g_view, view, sizeof view);
    if (n > 0) {
        pick_quad_prog(q, n);
        glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)sizeof(DiriQuad) * n, q, GL_STREAM_DRAW);
        blur_pictures(q, n);
        g_sur_drawing = sur_pictures(n, scale);
        g_sur_done[0] = g_sur_done[1] = false;
        g_sur_th = ph;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, to);
    glViewport(0, 0, pw, ph);
    if (part) { glEnable(GL_SCISSOR_TEST); glScissor(part[0], part[1], part[2], part[3]); }
    glClearColor(bg[0], bg[1], bg[2], bg[3]);
    glClear(GL_COLOR_BUFFER_BIT);
    if (n > 0) {
        glUniform4fv(g_u_view, 1, view);
        glUniform4f(g_u_origin, 0, 0, 0, 0);
        blur_walk(g_blur, g_blur_n, n, blur_span, blur_over);
        if (g_sur_drawing) sur_walk(INT32_MAX, INT32_MAX, g_sur_done, sur_run, sur_layer);
        g_sur_drawing = false;
    }
    if (part) glDisable(GL_SCISSOR_TEST);
}

void gfx_frame(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const int32_t part[4]) {
    static int64_t frame, whole; // whole: the last one that could differ anywhere
    frame++;
    if (!part) whole = frame;
    // The buffer holds the frame drawn `age` swaps ago. When only `part` has changed since, only
    // `part` is drawn: a spinner costs its own pixels, not the window's.
    EGLint age = 0;
    bool few = part && g_has_age && eglQuerySurface(g_dpy, g_surf, EGL_BUFFER_AGE_EXT, &age) && age > 0 && frame - age >= whole;
    EGLint rect[4] = {part ? part[0] : 0, part ? ph - part[1] - part[3] : 0, part ? part[2] : 0, part ? part[3] : 0};
    draw(0, q, n, lw, lh, scale, bg, pw, ph, few ? rect : NULL);
    if (!part || !g_swap_part || !g_swap_part(g_dpy, g_surf, rect, 1)) eglSwapBuffers(g_dpy, g_surf);
}

bool gfx_read(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, uint8_t *rgba) {
    if (!g_fbo) { glGenFramebuffers(1, &g_fbo); glGenRenderbuffers(1, &g_rbo); }
    glBindFramebuffer(GL_FRAMEBUFFER, g_fbo);
    glBindRenderbuffer(GL_RENDERBUFFER, g_rbo);
    if (pw != g_fbo_w || ph != g_fbo_h) {
        glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, pw, ph);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, g_rbo);
        g_fbo_w = pw;
        g_fbo_h = ph;
    }
    bool ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    if (ok) {
        draw(g_fbo, q, n, lw, lh, scale, bg, pw, ph, NULL);
        size_t row = (size_t)pw * 4;
        uint8_t *t = malloc(row * (size_t)ph);
        glReadPixels(0, 0, pw, ph, GL_RGBA, GL_UNSIGNED_BYTE, t);
        for (int32_t y = 0; y < ph; y++) memcpy(rgba + (size_t)y * row, t + (size_t)(ph - 1 - y) * row, row); // GL counts up
        free(t);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    return ok;
}

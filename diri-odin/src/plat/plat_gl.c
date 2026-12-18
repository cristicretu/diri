// The Linux window's pixels: EGL and OpenGL ES 3, one instanced draw a frame.
// GL rather than Vulkan: one draw call gains nothing from it, and GL is on every desktop.

#include "plat.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "quad_shader_src.h" // build_linux.sh makes it from quad.shader: k_quad_shader

void *plat_native_display(int32_t *platform); // plat_linux.c: the X display, or NULL for none

static EGLDisplay g_dpy = EGL_NO_DISPLAY;
static EGLContext g_ctx;
static EGLSurface g_surf = EGL_NO_SURFACE;
static EGLConfig g_cfg;
static GLuint g_prog, g_vao, g_vbo, g_tex[2], g_fbo, g_rbo;
static GLint g_u_view;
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

static GLuint shader(GLenum kind, const char *head) {
    GLuint s = glCreateShader(kind);
    const char *src[2] = {head, k_quad_shader};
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

    g_prog = glCreateProgram();
    glAttachShader(g_prog, shader(GL_VERTEX_SHADER, "#version 300 es\n#define VERTEX\n"));
    glAttachShader(g_prog, shader(GL_FRAGMENT_SHADER, "#version 300 es\n"));
    glLinkProgram(g_prog);
    GLint ok = 0;
    glGetProgramiv(g_prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[2048];
        glGetProgramInfoLog(g_prog, sizeof log, NULL, log);
        fprintf(stderr, "diri: shader link: %s\n", log);
        g_prog = 0;
        return false;
    }
    glUseProgram(g_prog);
    g_u_view = glGetUniformLocation(g_prog, "u_view");
    glUniform1i(glGetUniformLocation(g_prog, "atlas"), 0);
    glUniform1i(glGetUniformLocation(g_prog, "images"), 1);

    glGenVertexArrays(1, &g_vao);
    glBindVertexArray(g_vao);
    glGenBuffers(1, &g_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    for (GLuint i = 0; i < 7; i++) {
        glEnableVertexAttribArray(i);
        glVertexAttribPointer(i, 4, GL_FLOAT, GL_FALSE, sizeof(DiriQuad), (void *)(uintptr_t)(i * 16));
        glVertexAttribDivisor(i, 1);
    }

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
    const char *name = (const char *)glGetString(GL_RENDERER);
    if (name && (strstr(name, "llvmpipe") || strstr(name, "softpipe"))) g_gfx_min_frame_ms = 16;
    return true;
}

void gfx_upload(int32_t tex, int32_t x, int32_t y, int32_t w, int32_t h, const void *px) {
    if (!g_current) return;
    void *zero = px ? NULL : calloc((size_t)w * (size_t)h, tex ? 4 : 1);
    glActiveTexture(GL_TEXTURE0 + (GLenum)tex);
    glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, w, h, tex ? GL_RGBA : GL_RED, GL_UNSIGNED_BYTE, px ? px : zero);
    free(zero);
}

static void draw(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph) {
    glViewport(0, 0, pw, ph);
    glClearColor(bg[0], bg[1], bg[2], bg[3]);
    glClear(GL_COLOR_BUFFER_BIT);
    if (n <= 0) return;
    glUniform4f(g_u_view, lw, lh, scale, g_img_size ? (float)PLAT_IMG_ATLAS / (float)g_img_size : 1);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)sizeof(DiriQuad) * n, q, GL_STREAM_DRAW);
    glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, n);
}

void gfx_frame(const DiriQuad *q, int32_t n, float lw, float lh, float scale, const float bg[4], int32_t pw, int32_t ph, const int32_t part[4]) {
    static int64_t frame, whole; // whole: the last one that could differ anywhere
    frame++;
    if (!part) whole = frame;
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    // The buffer holds the frame drawn `age` swaps ago. When only `part` has changed since, only
    // `part` is drawn: a spinner costs its own pixels, not the window's.
    EGLint age = 0;
    bool few = part && g_has_age && eglQuerySurface(g_dpy, g_surf, EGL_BUFFER_AGE_EXT, &age) && age > 0 && frame - age >= whole;
    if (few) {
        glEnable(GL_SCISSOR_TEST);
        glScissor(part[0], ph - part[1] - part[3], part[2], part[3]);
    }
    draw(q, n, lw, lh, scale, bg, pw, ph);
    if (few) glDisable(GL_SCISSOR_TEST);
    EGLint rect[4] = {part ? part[0] : 0, part ? ph - part[1] - part[3] : 0, part ? part[2] : 0, part ? part[3] : 0};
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
        draw(q, n, lw, lh, scale, bg, pw, ph);
        size_t row = (size_t)pw * 4;
        uint8_t *t = malloc(row * (size_t)ph);
        glReadPixels(0, 0, pw, ph, GL_RGBA, GL_UNSIGNED_BYTE, t);
        for (int32_t y = 0; y < ph; y++) memcpy(rgba + (size_t)y * row, t + (size_t)(ph - 1 - y) * row, row); // GL counts up
        free(t);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    return ok;
}

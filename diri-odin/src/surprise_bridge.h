// What a send can turn into now and then: surprise.odin <-> surprise_bridge.m <-> platform_macos.m. Main thread only.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#define DIRI_SUR_COMMON_FLOATS 220

/* Matches Sur_Draw in surprise.odin: one draw of one program. */
typedef struct {
    int32_t prog;
    int32_t layer;        /* 0 behind the chat, 1 over the composer, 2 and 3 drawn small first (`low` 0, 1) */
    int32_t verts;        /* 4: a quad */
    int32_t strip;        /* 1: a strip, 0: triangles */
    int32_t first, count; /* instances; first is in floats */
    int32_t low;
    int32_t pad;
    float k[32];
} DiriSurDraw;

/* Matches Sur_Frame in surprise.odin. */
typedef struct {
    int32_t back;       /* layer 0 goes in at this quad */
    int32_t box0, box1; /* the composer's quads: drawn by the world, from their picture */
    int32_t note0, words0, note1; /* the message's: its bubble, then its words; layer 1 goes in after them. No message: all at box1 */
    float box_rect[4];  /* the pictures' places */
    float note_rect[4];
    float common[DIRI_SUR_COMMON_FLOATS]; /* U in surprise.shader */
    const DiriSurDraw *draws;
    const float *inst;
    int32_t draw_n, inst_n;
} DiriSurFrame;

bool diri_os_surprise_can(void); /* there is a graphics card to draw them with */
void diri_os_surprise_prepare(const int32_t *progs, int32_t n);
bool diri_os_surprise_ready(void);
void diri_os_surprise_frame(const DiriSurFrame *f); /* for the frame being built; NULL: none, and everything it held goes */
int32_t diri_os_surprise_bytes(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
typedef void (^DiriSurQuads)(id<MTLRenderCommandEncoder> enc, const float *rect, int32_t q0, int32_t q1);
void diri_sur_prepare(id<MTLDevice> dev, const int32_t *progs, int32_t n);
const DiriSurFrame *diri_sur_frame(void); /* NULL: nothing to draw */
bool diri_sur_encode_pre(id<MTLCommandBuffer> cb, id<MTLDevice> dev, float sc, DiriSurQuads quads);
void diri_sur_draw_layer(id<MTLRenderCommandEncoder> enc, int32_t layer);
#endif

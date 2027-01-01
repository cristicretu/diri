// What the surprises of the Linux and Windows windows share (plat_gl.c, plat_d3d.cpp): the programs, how
// large their pictures are, and the order the window is drawn in. surprise_bridge.m is the Mac's;
// surprise.odin says what to draw and when.
//
// The composer's quads and the message's are drawn into pictures of their own, and the window draws
// around them: layer 0 goes in behind the chat's overlays, layer 1 after the message.
#ifndef DIRI_PLAT_SURPRISE_H
#define DIRI_PLAT_SURPRISE_H

#include "plat.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define SUR_LOW 0.32f // clouds are soft: they are drawn this small

// The programs of surprise.shader, in the order of Sur_Prog in surprise.odin.
#define SUR_PROGS(X) \
    X(card_vs, card_fs) X(spots_vs, spots_fs) X(screen_vs, low_fs) \
    X(screen_vs, flood_tank) X(card_vs, flood_card) X(spots_vs, flood_bub) X(screen_vs, flood_jet) \
    X(screen_vs, zero_blob) X(screen_vs, zero_drop) \
    X(screen_vs, snow_bank) X(spin_vs, snow_ball) X(disc_vs, snow_clump) \
    X(screen_vs, cloud_sky) \
    X(screen_vs, foil_skin) X(cord_vs, cord_fs) \
    X(grass_vs, grass_fs) X(sheet_vs, sheet_fs) \
    X(screen_vs, falls_water) X(card_vs, falls_card) X(spray_vs, spray_fs) \
    X(stem_vs, stem_fs) X(seed_vs, seed_fs) X(core_vs, core_fs) X(card_vs, plate_fs) X(word_vs, word_fs) \
    X(leaf_vs, leaf_fs) X(card_vs, leaf_note) X(screen_vs, leaf_press) \
    X(lamp_vs, lamp_fs) X(card_vs, lamp_box) X(screen_vs, lamp_halo) X(screen_vs, lamp_note)
#define SUR_ONE(v, f) +1
enum { SUR_PROG_N = 0 SUR_PROGS(SUR_ONE), SUR_PRESS = 27 };
enum { SUR_BOX, SUR_NOTE, SUR_WORDS, SUR_LOW0, SUR_LOW1, SUR_LEAF, SUR_PICS }; // SUR_BOX … SUR_WORDS, and the leaves: with smaller copies
enum { SUR_LEAF_W = 1024, SUR_LEAF_H = 256, SUR_VOL = 32 };

// This frame's, kept until the window is drawn: surprise.odin's own memory may move before that.
static DiriSurFrame g_sur;
static bool g_sur_on, g_sur_pressed;
static DiriSurDraw *g_sur_draws;
static float *g_sur_inst;
static int32_t g_sur_draws_cap, g_sur_inst_cap;

static bool sur_keep(const DiriSurFrame *f) {
    if (f->draw_n > g_sur_draws_cap) {
        void *p = realloc(g_sur_draws, sizeof(DiriSurDraw) * (size_t)f->draw_n);
        if (!p) return false;
        g_sur_draws = (DiriSurDraw *)p;
        g_sur_draws_cap = f->draw_n;
    }
    if (f->inst_n > g_sur_inst_cap) {
        void *p = realloc(g_sur_inst, sizeof(float) * (size_t)f->inst_n);
        if (!p) return false;
        g_sur_inst = (float *)p;
        g_sur_inst_cap = f->inst_n;
    }
    g_sur = *f;
    if (f->draw_n > 0) memcpy(g_sur_draws, f->draws, sizeof(DiriSurDraw) * (size_t)f->draw_n);
    if (f->inst_n > 0) memcpy(g_sur_inst, f->inst, sizeof(float) * (size_t)f->inst_n);
    g_sur.draws = g_sur_draws;
    g_sur.inst = g_sur_inst;
    return true;
}
static void sur_forget(void) {
    free(g_sur_draws);
    free(g_sur_inst);
    g_sur_draws = NULL;
    g_sur_inst = NULL;
    g_sur_draws_cap = g_sur_inst_cap = 0;
    g_sur_on = g_sur_pressed = false;
}

static uint8_t *sur_noise(void) { // malloc'd, SUR_VOL in each direction; the Mac's own numbers
    size_t n = (size_t)SUR_VOL * SUR_VOL * SUR_VOL;
    uint8_t *t = (uint8_t *)malloc(n);
    uint32_t s = 2463534242u;
    for (size_t i = 0; t && i < n; i++) { s ^= s << 13; s ^= s >> 17; s ^= s << 5; t[i] = (uint8_t)(s >> 11); }
    return t;
}

static int32_t sur_px(float v) { int32_t n = (int32_t)lroundf(v); return n < 1 ? 1 : n; }

// The composer, the message, its words: which quads, and where they lie.
static void sur_shot(int32_t i, const float **r, int32_t *q0, int32_t *q1) {
    *r = i == SUR_BOX ? g_sur.box_rect : g_sur.note_rect;
    *q0 = i == SUR_BOX ? g_sur.box0 : i == SUR_NOTE ? g_sur.note0 : g_sur.words0;
    *q1 = i == SUR_BOX ? g_sur.box1 : g_sur.note1;
}
// quad.shader's uniforms, for one of them.
static void sur_quads_view(const float r[4], float scale, float img_k, float u[12]) {
    float v[12] = {r[2], r[3], scale, img_k, 0, 0, 0, 0, r[0], r[1], 0, 0};
    memcpy(u, v, sizeof v);
}
static bool sur_whole(int32_t n) { // what surprise.odin says fits the frame being drawn
    const DiriSurFrame *f = &g_sur;
    return f->back >= 0 && f->box0 >= 0 && f->box1 > f->box0 && f->box1 <= n && f->note1 >= f->note0 && f->note0 >= 0 && f->words0 >= f->note0 && f->words0 <= f->note1 && f->note1 <= n;
}
static bool sur_has_layer(int32_t layer) {
    for (int32_t i = 0; i < g_sur.draw_n; i++) if (g_sur.draws[i].layer == layer) return true;
    return false;
}

// Draws quads [from, to) without the composer and the message, and the layers where they belong.
// done: which layers are drawn already. From INT32_MAX: only those left.
static void sur_walk(int32_t from, int32_t to, bool done[2], void (*run)(int32_t from, int32_t to), void (*layer)(int32_t i)) {
    const int32_t at[2] = {g_sur.back, g_sur.note1}, mark[5] = {g_sur.back, g_sur.box0, g_sur.box1, g_sur.note0, g_sur.note1};
    for (;;) {
        for (int32_t i = 0; i < 2; i++) if (!done[i] && from >= at[i]) { done[i] = true; layer(i); }
        if (from >= to) return;
        int32_t next = to;
        for (int32_t i = 0; i < 5; i++) if (mark[i] > from && mark[i] < next) next = mark[i];
        if (!(from >= g_sur.box0 && from < g_sur.box1) && !(from >= g_sur.note0 && from < g_sur.note1)) run(from, next);
        from = next;
    }
}

#endif

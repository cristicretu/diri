// The icons in icons.inc.h, drawn without Core Graphics: the few CG calls that file makes, over a
// small anti-aliased polygon fill. Sixteen rows a pixel, exact across: icons are 8 to 128 px.

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

typedef double CGFloat;
typedef struct { float x, y; } Pt;
typedef struct { Pt *pts; int n, cap; int *starts; bool *closed; int subs, sub_cap; Pt at; } Path;
typedef Path *CGMutablePathRef;
typedef struct { double a, d, tx, ty; float alpha, line_w; } State;
typedef struct { State s, saved[8]; int depth; Path *path; int px; uint8_t *cov; } Ctx;
typedef Ctx *CGContextRef;
enum { kCGLineCapRound, kCGLineJoinRound };

static Path *CGPathCreateMutable(void) { return calloc(1, sizeof(Path)); }
static void CGPathRelease(Path *p) { free(p->pts); free(p->starts); free(p->closed); free(p); }

static void path_pt(Path *p, double x, double y) {
    if (p->n == p->cap) p->pts = realloc(p->pts, sizeof(Pt) * (size_t)(p->cap = p->cap ? p->cap * 2 : 128));
    p->pts[p->n++] = p->at = (Pt){(float)x, (float)y};
}
static void CGPathMoveToPoint(Path *p, void *m, double x, double y) {
    (void)m;
    if (p->subs == p->sub_cap) {
        p->sub_cap = p->sub_cap ? p->sub_cap * 2 : 16;
        p->starts = realloc(p->starts, sizeof(int) * (size_t)p->sub_cap);
        p->closed = realloc(p->closed, sizeof(bool) * (size_t)p->sub_cap);
    }
    p->closed[p->subs] = false;
    p->starts[p->subs++] = p->n;
    path_pt(p, x, y);
}
static void path_open(Path *p) { // drawing on after a close starts again where it closed
    if (p->subs && !p->closed[p->subs - 1]) return;
    Pt at = p->at;
    CGPathMoveToPoint(p, NULL, at.x, at.y);
}
static void CGPathAddLineToPoint(Path *p, void *m, double x, double y) { (void)m; path_open(p); path_pt(p, x, y); }
static void CGPathAddCurveToPoint(Path *p, void *m, double x1, double y1, double x2, double y2, double x, double y) {
    (void)m;
    path_open(p);
    Pt a = p->at;
    for (int i = 1; i <= 12; i++) {
        double t = i / 12.0, u = 1 - t;
        path_pt(p, u * u * u * a.x + 3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t * x, u * u * u * a.y + 3 * u * u * t * y1 + 3 * u * t * t * y2 + t * t * t * y);
    }
}
static void CGPathAddQuadCurveToPoint(Path *p, void *m, double x1, double y1, double x, double y) {
    Pt a = p->at;
    CGPathAddCurveToPoint(p, m, a.x + (x1 - a.x) * 2 / 3, a.y + (y1 - a.y) * 2 / 3, x + (x1 - x) * 2 / 3, y + (y1 - y) * 2 / 3, x, y);
}
static void CGPathCloseSubpath(Path *p) {
    if (!p->subs || p->closed[p->subs - 1]) return;
    p->closed[p->subs - 1] = true;
    p->at = p->pts[p->starts[p->subs - 1]];
}

static void CGContextSaveGState(Ctx *c) { c->saved[c->depth++] = c->s; }
static void CGContextRestoreGState(Ctx *c) { c->s = c->saved[--c->depth]; }
static void CGContextTranslateCTM(Ctx *c, double x, double y) { c->s.tx += x * c->s.a; c->s.ty += y * c->s.d; }
static void CGContextScaleCTM(Ctx *c, double x, double y) { c->s.a *= x; c->s.d *= y; }
static void CGContextSetAlpha(Ctx *c, double a) { c->s.alpha = (float)a; }
static void CGContextSetLineWidth(Ctx *c, double w) { c->s.line_w = (float)w; }
static void CGContextSetRGBFillColor(Ctx *c, double r, double g, double b, double a) { (void)c; (void)r; (void)g; (void)b; (void)a; }
static void CGContextSetRGBStrokeColor(Ctx *c, double r, double g, double b, double a) { (void)c; (void)r; (void)g; (void)b; (void)a; }
static void CGContextSetLineCap(Ctx *c, int k) { (void)c; (void)k; }
static void CGContextSetLineJoin(Ctx *c, int k) { (void)c; (void)k; }
static void CGContextAddPath(Ctx *c, Path *p) { c->path = p; }

typedef struct { float x0, y0, x1, y1; int dir; } Edge;
typedef struct { Edge *e; int n, cap; } Edges;

static void edge(Edges *l, Pt a, Pt b) {
    if (a.y == b.y) return;
    if (l->n == l->cap) l->e = realloc(l->e, sizeof(Edge) * (size_t)(l->cap = l->cap ? l->cap * 2 : 256));
    l->e[l->n++] = a.y < b.y ? (Edge){a.x, a.y, b.x, b.y, 1} : (Edge){b.x, b.y, a.x, a.y, -1};
}

static Pt dev(Ctx *c, Pt p) { return (Pt){(float)(p.x * c->s.a + c->s.tx), (float)(c->px - (p.y * c->s.d + c->s.ty))}; }

static void fill(Ctx *c, Edges *l, bool even_odd) {
    enum { SUB = 16 };
    float *row = malloc(sizeof(float) * (size_t)(c->px + 2));
    struct Cross { float x; int dir; } *xs = malloc(sizeof(struct Cross) * (size_t)(l->n + 1));
    for (int y = 0; y < c->px; y++) {
        memset(row, 0, sizeof(float) * (size_t)(c->px + 2));
        for (int s = 0; s < SUB; s++) {
            float sy = (float)y + ((float)s + 0.5f) / SUB;
            int n = 0;
            for (int i = 0; i < l->n; i++) {
                Edge *e = &l->e[i];
                if (sy < e->y0 || sy >= e->y1) continue;
                float x = e->x0 + (sy - e->y0) * (e->x1 - e->x0) / (e->y1 - e->y0);
                int j = n++;
                while (j > 0 && xs[j - 1].x > x) { xs[j] = xs[j - 1]; j--; }
                xs[j].x = x;
                xs[j].dir = e->dir;
            }
            int wind = 0;
            for (int i = 0; i + 1 < n; i++) {
                wind += xs[i].dir;
                if (even_odd ? !(i % 2 == 0) : wind == 0) continue;
                float a = fmaxf(0, xs[i].x), b = fminf((float)c->px, xs[i + 1].x);
                for (int x = (int)a; x < c->px && (float)x < b; x++) row[x] += fminf(b, (float)x + 1) - fmaxf(a, (float)x);
            }
        }
        for (int x = 0; x < c->px; x++) {
            float v = fminf(1, row[x] / SUB) * c->s.alpha;
            uint8_t *d = &c->cov[y * c->px + x];
            *d = (uint8_t)lroundf((float)*d + v * (255.0f - (float)*d));
        }
    }
    free(xs);
    free(row);
}

static void fill_path(Ctx *c, bool even_odd) {
    Edges l = {0};
    Path *p = c->path;
    for (int s = 0; s < p->subs; s++) {
        int a = p->starts[s], b = s + 1 < p->subs ? p->starts[s + 1] : p->n;
        for (int i = a; i < b; i++) edge(&l, dev(c, p->pts[i]), dev(c, p->pts[i + 1 < b ? i + 1 : a]));
    }
    fill(c, &l, even_odd);
    free(l.e);
}
static void CGContextFillPath(Ctx *c) { fill_path(c, false); }
static void CGContextEOFillPath(Ctx *c) { fill_path(c, true); }

// Each segment is a box and each point a disc, all wound the same way, so overlaps just add up.
static void CGContextStrokePath(Ctx *c) {
    Edges l = {0};
    Path *p = c->path;
    float r = (float)(c->s.line_w * fabs(c->s.a)) * 0.5f;
    for (int s = 0; s < p->subs; s++) {
        int a = p->starts[s], b = s + 1 < p->subs ? p->starts[s + 1] : p->n;
        for (int i = a; i < b; i++) {
            Pt q = dev(c, p->pts[i]), prev = {q.x + r, q.y};
            for (int k = 1; k <= 24; k++) {
                float t = (float)k * 6.2831853f / 24;
                Pt at = {q.x + r * cosf(t), q.y + r * sinf(t)};
                edge(&l, prev, at);
                prev = at;
            }
            if (i + 1 == b && !p->closed[s]) break;
            Pt e = dev(c, p->pts[i + 1 < b ? i + 1 : a]);
            float dx = e.x - q.x, dy = e.y - q.y, len = sqrtf(dx * dx + dy * dy);
            if (len < 1e-5f) continue;
            float nx = -dy / len * r, ny = dx / len * r;
            Pt box[4] = {{q.x - nx, q.y - ny}, {e.x - nx, e.y - ny}, {e.x + nx, e.y + ny}, {q.x + nx, q.y + ny}};
            for (int k = 0; k < 4; k++) edge(&l, box[k], box[(k + 1) & 3]);
        }
    }
    fill(c, &l, false);
    free(l.e);
}

#include "../icons.inc.h"

void icons_raster(bool logo, int32_t id, int32_t px, uint8_t *out) {
    memset(out, 0, (size_t)(px * px));
    Ctx c = {.s = {1, 1, 0, 0, 1, 1}, .px = px, .cov = out};
    if (logo) draw_cg_agent_logo(&c, id, px);
    else draw_cg_ui_icon(&c, id, px);
}

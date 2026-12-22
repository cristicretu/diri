// Every icon and logo the app draws: SVG path data, the path parser and the drawing. Core Graphics
// calls only; platform_macos.m includes it after Cocoa, src/plat/plat_icons.c after a small
// rasterizer with the same names.

static void svg_skip_sep(const char **p) {
    while (**p == ' ' || **p == '\t' || **p == '\r' || **p == '\n' || **p == ',') (*p)++;
}

static bool svg_has_num(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n' || *p == ',') p++;
    return (*p >= '0' && *p <= '9') || *p == '.' || *p == '-' || *p == '+';
}

static double svg_read_num(const char **p) {
    svg_skip_sep(p);
    const char *s = *p;
    double sign = 1.0;
    if (*s == '-') { sign = -1.0; s++; }
    else if (*s == '+') { s++; }
    double val = 0.0;
    while (*s >= '0' && *s <= '9') { val = val * 10.0 + (*s - '0'); s++; }
    if (*s == '.') {
        s++;
        double frac = 0.1;
        while (*s >= '0' && *s <= '9') { val += (*s - '0') * frac; frac *= 0.1; s++; }
    }
    if (*s == 'e' || *s == 'E') {
        s++;
        int esign = 1, exp = 0;
        if (*s == '-') { esign = -1; s++; }
        else if (*s == '+') { s++; }
        while (*s >= '0' && *s <= '9') { exp = exp * 10 + (*s - '0'); s++; }
        val *= pow(10.0, esign * exp);
    }
    *p = s;
    return sign * val;
}

static int svg_read_flag(const char **p) {
    svg_skip_sep(p);
    if (**p == '0' || **p == '1') {
        int f = (**p == '1') ? 1 : 0;
        (*p)++;
        return f;
    }
    return (int)svg_read_num(p);
}

// W3C SVG 1.1 F.6.5 endpoint-to-center elliptical arc -> cubic Bezier segments
static void svg_add_arc(CGMutablePathRef path, double x1, double y1, double rx, double ry,
                        double phi_deg, int large_arc, int sweep, double x2, double y2) {
    if (fabs(x1 - x2) < 1e-9 && fabs(y1 - y2) < 1e-9) return;
    rx = fabs(rx); ry = fabs(ry);
    if (rx < 1e-9 || ry < 1e-9) {
        CGPathAddLineToPoint(path, NULL, (CGFloat)x2, (CGFloat)y2);
        return;
    }
    double phi = phi_deg * (M_PI / 180.0);
    double cp = cos(phi), sp = sin(phi);
    double dx2 = (x1 - x2) * 0.5, dy2 = (y1 - y2) * 0.5;
    double x1p = cp * dx2 + sp * dy2;
    double y1p = -sp * dx2 + cp * dy2;
    double rx2 = rx * rx, ry2 = ry * ry;
    double x1p2 = x1p * x1p, y1p2 = y1p * y1p;
    double lam = x1p2 / rx2 + y1p2 / ry2;
    if (lam > 1.0) {
        double s = sqrt(lam);
        rx *= s; ry *= s;
        rx2 = rx * rx; ry2 = ry * ry;
    }
    double num = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2;
    double den = rx2 * y1p2 + ry2 * x1p2;
    double sq = (den > 1e-12 && num > 0.0) ? sqrt(num / den) : 0.0;
    if (large_arc == sweep) sq = -sq;
    double cxp = sq * (rx * y1p / ry);
    double cyp = sq * (-ry * x1p / rx);
    double cx = cp * cxp - sp * cyp + (x1 + x2) * 0.5;
    double cy = sp * cxp + cp * cyp + (y1 + y2) * 0.5;

    double ux = (x1p - cxp) / rx, uy = (y1p - cyp) / ry;
    double vx = (-x1p - cxp) / rx, vy = (-y1p - cyp) / ry;
    double t1 = atan2(uy, ux);
    double dt = atan2(ux * vy - uy * vx, ux * vx + uy * vy);
    if (!sweep && dt > 0.0) dt -= 2.0 * M_PI;
    else if (sweep && dt < 0.0) dt += 2.0 * M_PI;

    int segs = (int)ceil(fabs(dt) / (M_PI * 0.5));
    if (segs < 1) segs = 1;
    double dseg = dt / (double)segs;
    double alpha = (4.0 / 3.0) * tan(dseg * 0.25);

    for (int i = 0; i < segs; i++) {
        double a1 = t1 + i * dseg;
        double a2 = a1 + dseg;
        double c1 = cos(a1), s1 = sin(a1);
        double c2 = cos(a2), s2 = sin(a2);
        double p1x = c1 - alpha * s1, p1y = s1 + alpha * c1;
        double p2x = c2 + alpha * s2, p2y = s2 - alpha * c2;
        double ex = cp * (rx * c2) - sp * (ry * s2) + cx;
        double ey = sp * (rx * c2) + cp * (ry * s2) + cy;
        double c1x = cp * (rx * p1x) - sp * (ry * p1y) + cx;
        double c1y = sp * (rx * p1x) + cp * (ry * p1y) + cy;
        double c2x = cp * (rx * p2x) - sp * (ry * p2y) + cx;
        double c2y = sp * (rx * p2x) + cp * (ry * p2y) + cy;
        CGPathAddCurveToPoint(path, NULL, (CGFloat)c1x, (CGFloat)c1y, (CGFloat)c2x, (CGFloat)c2y, (CGFloat)ex, (CGFloat)ey);
    }
}

static void svg_append_d(CGMutablePathRef path, const char *d) {
    const char *p = d;
    double cx = 0, cy = 0, sx = 0, sy = 0;
    double last_cpx = 0, last_cpy = 0;
    char cmd = 0, prev_cmd = 0;

    while (*p) {
        svg_skip_sep(&p);
        if (!*p) break;
        if ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z')) {
            cmd = *p++;
        } else if (!cmd) {
            break;
        }
        bool rel = (cmd >= 'a' && cmd <= 'z');
        char u = rel ? (char)(cmd - 32) : cmd;

        if (u == 'Z') {
            CGPathCloseSubpath(path);
            cx = sx; cy = sy;
            prev_cmd = u;
            cmd = 0;
            continue;
        }
        if (u == 'M') {
            double x = svg_read_num(&p), y = svg_read_num(&p);
            if (rel) { x += cx; y += cy; }
            CGPathMoveToPoint(path, NULL, (CGFloat)x, (CGFloat)y);
            cx = sx = x; cy = sy = y;
            prev_cmd = 'M';
            cmd = rel ? 'l' : 'L';
            continue;
        }
        if (!svg_has_num(p)) { cmd = 0; continue; }

        switch (u) {
            case 'L': {
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                CGPathAddLineToPoint(path, NULL, (CGFloat)x, (CGFloat)y);
                cx = x; cy = y;
                break;
            }
            case 'H': {
                double x = svg_read_num(&p);
                if (rel) x += cx;
                CGPathAddLineToPoint(path, NULL, (CGFloat)x, (CGFloat)cy);
                cx = x;
                break;
            }
            case 'V': {
                double y = svg_read_num(&p);
                if (rel) y += cy;
                CGPathAddLineToPoint(path, NULL, (CGFloat)cx, (CGFloat)y);
                cy = y;
                break;
            }
            case 'C': {
                double x1 = svg_read_num(&p), y1 = svg_read_num(&p);
                double x2 = svg_read_num(&p), y2 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x1 += cx; y1 += cy; x2 += cx; y2 += cy; x += cx; y += cy; }
                CGPathAddCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x2, (CGFloat)y2, (CGFloat)x, (CGFloat)y);
                last_cpx = x2; last_cpy = y2;
                cx = x; cy = y;
                break;
            }
            case 'S': {
                double x1 = (prev_cmd == 'C' || prev_cmd == 'S') ? (2.0 * cx - last_cpx) : cx;
                double y1 = (prev_cmd == 'C' || prev_cmd == 'S') ? (2.0 * cy - last_cpy) : cy;
                double x2 = svg_read_num(&p), y2 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x2 += cx; y2 += cy; x += cx; y += cy; }
                CGPathAddCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x2, (CGFloat)y2, (CGFloat)x, (CGFloat)y);
                last_cpx = x2; last_cpy = y2;
                cx = x; cy = y;
                break;
            }
            case 'Q': {
                double x1 = svg_read_num(&p), y1 = svg_read_num(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x1 += cx; y1 += cy; x += cx; y += cy; }
                CGPathAddQuadCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x, (CGFloat)y);
                last_cpx = x1; last_cpy = y1;
                cx = x; cy = y;
                break;
            }
            case 'T': {
                double x1 = (prev_cmd == 'Q' || prev_cmd == 'T') ? (2.0 * cx - last_cpx) : cx;
                double y1 = (prev_cmd == 'Q' || prev_cmd == 'T') ? (2.0 * cy - last_cpy) : cy;
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                CGPathAddQuadCurveToPoint(path, NULL, (CGFloat)x1, (CGFloat)y1, (CGFloat)x, (CGFloat)y);
                last_cpx = x1; last_cpy = y1;
                cx = x; cy = y;
                break;
            }
            case 'A': {
                double rx = svg_read_num(&p), ry = svg_read_num(&p);
                double rot = svg_read_num(&p);
                int la = svg_read_flag(&p), sw = svg_read_flag(&p);
                double x = svg_read_num(&p), y = svg_read_num(&p);
                if (rel) { x += cx; y += cy; }
                svg_add_arc(path, cx, cy, rx, ry, rot, la, sw, x, y);
                cx = x; cy = y;
                break;
            }
            default:
                cmd = 0;
                break;
        }
        prev_cmd = u;
    }
}

static void draw_svg_paths(CGContextRef ctx, CGFloat s, CGFloat vb_w, CGFloat vb_h,
                           const char *const *paths, int count, bool even_odd) {
    CGFloat pad = s * 0.06;
    CGFloat avail = s - pad * 2.0;
    CGFloat sc = avail / ((vb_w > vb_h) ? vb_w : vb_h);
    CGFloat ox = (s - vb_w * sc) * 0.5;
    CGFloat oy = (s - vb_h * sc) * 0.5;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, ox, s - oy);
    CGContextScaleCTM(ctx, sc, -sc);
    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);

    CGMutablePathRef mp = CGPathCreateMutable();
    for (int i = 0; i < count; i++) {
        svg_append_d(mp, paths[i]);
    }
    CGContextAddPath(ctx, mp);
    if (even_odd) CGContextEOFillPath(ctx);
    else CGContextFillPath(ctx);
    CGPathRelease(mp);
    CGContextRestoreGState(ctx);
}

// Official Untitled UI stroke renderer (viewBox 0 0 24 24, round caps & joins, crisp Retina antialiasing!)
static void draw_svg_stroke_paths(CGContextRef ctx, CGFloat s,
                                  const char *const *paths, int count, CGFloat stroke_w) {
    CGFloat pad = s * 0.08;
    CGFloat avail = s - pad * 2.0;
    CGFloat sc = avail / 24.0;
    CGFloat ox = (s - 24.0 * sc) * 0.5;
    CGFloat oy = (s - 24.0 * sc) * 0.5;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, ox, s - oy);
    CGContextScaleCTM(ctx, sc, -sc);
    CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 1.0);
    CGContextSetLineWidth(ctx, stroke_w);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    CGMutablePathRef mp = CGPathCreateMutable();
    for (int i = 0; i < count; i++) {
        svg_append_d(mp, paths[i]);
    }
    CGContextAddPath(ctx, mp);
    CGContextStrokePath(ctx);
    CGPathRelease(mp);
    CGContextRestoreGState(ctx);
}

// Project glyphs (lucide geometry, ISC): the icons a project can wear in the sidebar
// (project_style.odin). UI icon ids 100..155; keep the order in sync with PS_GLYPHS there.
#define DIRI_PROJECT_GLYPH_BASE 100
#define DIRI_PROJECT_GLYPH_COUNT 56
static const char *const k_project_glyphs[DIRI_PROJECT_GLYPH_COUNT] = {
        /* 100 folder */ "M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z",
        /* 101 briefcase */ "M16 20V4a2 2 0 0 0-2-2h-4a2 2 0 0 0-2 2v16 M4 6h16a2 2 0 0 1 2 2v10a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-10a2 2 0 0 1 2 -2Z",
        /* 102 circle-dollar-sign */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M16 8h-6a2 2 0 1 0 0 4h4a2 2 0 1 1 0 4H8 M12 18V6",
        /* 103 wallet */ "M19 7V4a1 1 0 0 0-1-1H5a2 2 0 0 0 0 4h15a1 1 0 0 1 1 1v4h-3a2 2 0 0 0 0 4h3a1 1 0 0 0 1-1v-2a1 1 0 0 0-1-1 M3 5v14a2 2 0 0 0 2 2h15a1 1 0 0 0 1-1v-4",
        /* 104 chart-line */ "M3 3v16a2 2 0 0 0 2 2h16 M19 9l-5 5-4-4-3 3",
        /* 105 building-2 */ "M10 12h4 M10 8h4 M14 21v-3a2 2 0 0 0-4 0v3 M6 10H4a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V9a2 2 0 0 0-2-2h-2 M6 21V5a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v16",
        /* 106 mail */ "M22 7l-8.991 5.727a2 2 0 0 1-2.009 0L2 7 M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-16a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z",
        /* 107 calendar */ "M8 2v3 M16 2v3 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M3 9h18",
        /* 108 code-xml */ "M18 16l 4-4-4-4 M6 8l-4 4 4 4 M14.5 4l-5 16",
        /* 109 square-terminal */ "M7 11l 2-2-2-2 M11 13h4 M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z",
        /* 110 database */ "M3 5a9 3 0 1 0 18 0a9 3 0 1 0 -18 0Z M3 5V19A9 3 0 0 0 21 19V5 M3 12A9 3 0 0 0 21 12",
        /* 111 cpu */ "M12 20v2 M12 2v2 M17 20v2 M17 2v2 M2 12h2 M2 17h2 M2 7h2 M20 12h2 M20 17h2 M20 7h2 M7 20v2 M7 2v2 M6 4h12a2 2 0 0 1 2 2v12a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-12a2 2 0 0 1 2 -2Z M9 8h6a1 1 0 0 1 1 1v6a1 1 0 0 1 -1 1h-6a1 1 0 0 1 -1 -1v-6a1 1 0 0 1 1 -1Z",
        /* 112 bug */ "M12 20v-9 M14 7a4 4 0 0 1 4 4v3a6 6 0 0 1-12 0v-3a4 4 0 0 1 4-4z M14.12 3.88 16 2 M21 21a4 4 0 0 0-3.81-4 M21 5a4 4 0 0 1-3.55 3.97 M22 13h-4 M3 21a4 4 0 0 1 3.81-4 M3 5a4 4 0 0 0 3.55 3.97 M6 13H2 M8 2l 1.88 1.88 M9 7.13V6a3 3 0 1 1 6 0v1.13",
        /* 113 bot */ "M12 8V4H8 M6 8h12a2 2 0 0 1 2 2v8a2 2 0 0 1 -2 2h-12a2 2 0 0 1 -2 -2v-8a2 2 0 0 1 2 -2Z M2 14h2 M20 14h2 M15 13v2 M9 13v2",
        /* 114 cloud */ "M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z",
        /* 115 globe */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20 M2 12h20",
        /* 116 book */ "M4 19.5v-15A2.5 2.5 0 0 1 6.5 2H19a1 1 0 0 1 1 1v18a1 1 0 0 1-1 1H6.5a1 1 0 0 1 0-5H20",
        /* 117 graduation-cap */ "M21.42 10.922a1 1 0 0 0-.019-1.838L12.83 5.18a2 2 0 0 0-1.66 0L2.6 9.08a1 1 0 0 0 0 1.832l8.57 3.908a2 2 0 0 0 1.66 0z M22 10v6 M6 12.5V16a6 3 0 0 0 12 0v-3.5",
        /* 118 pen-line */ "M13 21h8 M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z",
        /* 119 lightbulb */ "M15 14c.2-1 .7-1.7 1.5-2.5 1-.9 1.5-2.2 1.5-3.5A6 6 0 0 0 6 8c0 1 .2 2.2 1.5 3.5.7.7 1.3 1.5 1.5 2.5 M9 18h6 M10 22h4",
        /* 120 brain */ "M12 18V5 M15 13a4.17 4.17 0 0 1-3-4 4.17 4.17 0 0 1-3 4 M17.598 6.5A3 3 0 1 0 12 5a3 3 0 1 0-5.598 1.5 M17.997 5.125a4 4 0 0 1 2.526 5.77 M18 18a4 4 0 0 0 2-7.464 M19.967 17.483A4 4 0 1 1 12 18a4 4 0 1 1-7.967-.517 M6 18a4 4 0 0 1-2-7.464 M6.003 5.125a4 4 0 0 0-2.526 5.77",
        /* 121 flask-conical */ "M14 2v6a2 2 0 0 0 .245.96l5.51 10.08A2 2 0 0 1 18 22H6a2 2 0 0 1-1.755-2.96l5.51-10.08A2 2 0 0 0 10 8V2 M6.453 15h11.094 M8.5 2h7",
        /* 122 puzzle */ "M15.39 4.39a1 1 0 0 0 1.68-.474 2.5 2.5 0 1 1 3.014 3.015 1 1 0 0 0-.474 1.68l1.683 1.682a2.414 2.414 0 0 1 0 3.414L19.61 15.39a1 1 0 0 1-1.68-.474 2.5 2.5 0 1 0-3.014 3.015 1 1 0 0 1 .474 1.68l-1.683 1.682a2.414 2.414 0 0 1-3.414 0L8.61 19.61a1 1 0 0 0-1.68.474 2.5 2.5 0 1 1-3.014-3.015 1 1 0 0 0 .474-1.68l-1.683-1.682a2.414 2.414 0 0 1 0-3.414L4.39 8.61a1 1 0 0 1 1.68.474 2.5 2.5 0 1 0 3.014-3.015 1 1 0 0 1-.474-1.68l1.683-1.682a2.414 2.414 0 0 1 3.414 0z",
        /* 123 target */ "M2 12a10 10 0 1 0 20 0a10 10 0 1 0 -20 0Z M6 12a6 6 0 1 0 12 0a6 6 0 1 0 -12 0Z M10 12a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 124 palette */ "M12 22a1 1 0 0 1 0-20 10 9 0 0 1 10 9 5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l.3.4a1.75 1.75 0 0 1-1.4 2.8z M13 6.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M17 10.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M6 12.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z M8 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        /* 125 image */ "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 9a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M21 15l-3.086-3.086a2 2 0 0 0-2.828 0L6 21",
        /* 126 camera */ "M13.997 4a2 2 0 0 1 1.76 1.05l.486.9A2 2 0 0 0 18.003 7H20a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V9a2 2 0 0 1 2-2h1.997a2 2 0 0 0 1.759-1.048l.489-.904A2 2 0 0 1 10.004 4z M9 13a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        /* 127 film */ "M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-14a2 2 0 0 1 2 -2Z M7 3v18 M3 7.5h4 M3 12h18 M3 16.5h4 M17 3v18 M17 7.5h4 M17 16.5h4",
        /* 128 music */ "M9 18V5l12-2v13 M3 18a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z M15 16a3 3 0 1 0 6 0a3 3 0 1 0 -6 0Z",
        /* 129 headphones */ "M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a9 9 0 0 1 18 0v7a2 2 0 0 1-2 2h-1a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h3",
        /* 130 gamepad-2 */ "M6 11L10 11 M8 9L8 13 M15 12L15.01 12 M18 10L18.01 10 M17.32 5H6.68a4 4 0 0 0-3.978 3.59c-.006.052-.01.101-.017.152C2.604 9.416 2 14.456 2 16a3 3 0 0 0 3 3c1 0 1.5-.5 2-1l1.414-1.414A2 2 0 0 1 9.828 16h4.344a2 2 0 0 1 1.414.586L17 18c.5.5 1 1 2 1a3 3 0 0 0 3-3c0-1.545-.604-6.584-.685-7.258-.007-.05-.011-.1-.017-.151A4 4 0 0 0 17.32 5z",
        /* 131 smartphone */ "M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1 -2 2h-10a2 2 0 0 1 -2 -2v-16a2 2 0 0 1 2 -2Z M12 18h.01",
        /* 132 message-circle */ "M2.992 16.342a2 2 0 0 1 .094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-.998a2 2 0 0 1 1.099.092 10 10 0 1 0-4.777-4.719",
        /* 133 users */ "M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2 M16 3.128a4 4 0 0 1 0 7.744 M22 21v-2a4 4 0 0 0-3-3.87 M5 7a4 4 0 1 0 8 0a4 4 0 1 0 -8 0Z",
        /* 134 bell */ "M10.268 21a2 2 0 0 0 3.464 0 M3.262 15.326A1 1 0 0 0 4 17h16a1 1 0 0 0 .74-1.673C19.41 13.956 18 12.499 18 8A6 6 0 0 0 6 8c0 4.499-1.411 5.956-2.738 7.326",
        /* 135 lock */ "M5 11h14a2 2 0 0 1 2 2v7a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2v-7a2 2 0 0 1 2 -2Z M7 11V7a5 5 0 0 1 10 0v4",
        /* 136 key-round */ "M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z M16 7.5a0.5 0.5 0 1 0 1 0a0.5 0.5 0 1 0 -1 0Z",
        /* 137 shield */ "M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z",
        /* 138 wrench */ "M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z",
        /* 139 flag */ "M4 22V4a1 1 0 0 1 .4-.8A6 6 0 0 1 8 2c3 0 5 2 7.333 2q2 0 3.067-.8A1 1 0 0 1 20 4v10a1 1 0 0 1-.4.8A6 6 0 0 1 16 16c-3 0-5-2-8-2a6 6 0 0 0-4 1.528",
        /* 140 house */ "M15 21v-8a1 1 0 0 0-1-1h-4a1 1 0 0 0-1 1v8 M3 10a2 2 0 0 1 .709-1.528l7-6a2 2 0 0 1 2.582 0l7 6A2 2 0 0 1 21 10v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z",
        /* 141 shopping-cart */ "M2.05 2.05l 1.099-.028a1 1 0 0 1 1.008.815l2.69 14.347A1 1 0 0 0 7.83 18H18 M4.563 5h16.435a1 1 0 0 1 .981 1.204l-1.026 6.226A2 2 0 0 1 18.962 14H6.25 M16 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M6 20a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 142 gift */ "M12 7v14 M20 11v8a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-8 M7.5 7a1 1 0 0 1 0-5A4.8 8 0 0 1 12 7a4.8 8 0 0 1 4.5-5 1 1 0 0 1 0 5 M4 7h16a1 1 0 0 1 1 1v2a1 1 0 0 1 -1 1h-16a1 1 0 0 1 -1 -1v-2a1 1 0 0 1 1 -1Z",
        /* 143 coffee */ "M10 2v2 M14 2v2 M16 8a1 1 0 0 1 1 1v8a4 4 0 0 1-4 4H7a4 4 0 0 1-4-4V9a1 1 0 0 1 1-1h14a4 4 0 1 1 0 8h-1 M6 2v2",
        /* 144 utensils */ "M3 2v7c0 1.1.9 2 2 2h4a2 2 0 0 0 2-2V2 M7 2v20 M21 15V2a5 5 0 0 0-5 5v6c0 1.1.9 2 2 2h3Zm0 0v7",
        /* 145 heart */ "M2 9.5a5.5 5.5 0 0 1 9.591-3.676.56.56 0 0 0 .818 0A5.49 5.49 0 0 1 22 9.5c0 2.29-1.5 4-3 5.5l-5.492 5.313a2 2 0 0 1-3 .019L5 15c-1.5-1.5-3-3.2-3-5.5",
        /* 146 star */ "M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z",
        /* 147 trophy */ "M10 14.66V17a1 1 0 0 1-1 1 2 2 0 0 0-2 2v2 M14 14.66V17a1 1 0 0 0 1 1 2 2 0 0 1 2 2v2 M17.916 10H19.5A2.5 2.5 0 0 0 22 7.5V5a1 1 0 0 0-1-1h-3 M4 22h16 M6 9a6 6 0 0 0 12 0V3a1 1 0 0 0-1-1H7a1 1 0 0 0-1 1z M6.084 10H4.5A2.5 2.5 0 0 1 2 7.5V5a1 1 0 0 1 1-1h3",
        /* 148 rocket */ "M12 15v5s3.03-.55 4-2c1.08-1.62 0-5 0-5 M4.5 16.5c-1.5 1.26-2 5-2 5s3.74-.5 5-2c.71-.84.7-2.13-.09-2.91a2.18 2.18 0 0 0-2.91-.09 M9 12a22 22 0 0 1 2-3.95A12.88 12.88 0 0 1 22 2c0 2.72-.78 7.5-6 11a22.4 22.4 0 0 1-4 2z M9 12H4s.55-3.03 2-4c1.62-1.08 5 .05 5 .05",
        /* 149 plane */ "M17.8 19.2 16 11l3.5-3.5C21 6 21.5 4 21 3c-1-.5-3 0-4.5 1.5L13 8 4.8 6.2c-.5-.1-.9.1-1.1.5l-.3.5c-.2.5-.1 1 .3 1.3L9 12l-2 3H4l-1 1 3 2 2 3 1-1v-3l3-2 3.5 5.3c.3.4.8.5 1.3.3l.5-.2c.4-.3.6-.7.5-1.2z",
        /* 150 map */ "M14.106 5.553a2 2 0 0 0 1.788 0l3.659-1.83A1 1 0 0 1 21 4.619v12.764a1 1 0 0 1-.553.894l-4.553 2.277a2 2 0 0 1-1.788 0l-4.212-2.106a2 2 0 0 0-1.788 0l-3.659 1.83A1 1 0 0 1 3 19.381V6.618a1 1 0 0 1 .553-.894l4.553-2.277a2 2 0 0 1 1.788 0z M15 5.764v15 M9 3.236v15",
        /* 151 mountain */ "M8 3l 4 8 5-5 5 15H2L8 3z",
        /* 152 leaf */ "M11 20a10 10 0 0010-10 25.9 25.9 0 00-1.04-7.281 1 1 0 00-1.755-.325C15.833 5.5 13 5.5 9.8 6.1A7 7 0 0011 20 M2 21a5 5 0 012.911-4.544C7.613 15.212 8.351 15.24 11 13",
        /* 153 zap */ "M15.914 4a1.5 1.5 0 00-2.474-1.561l-9 9A1.5 1.5 0 005.5 14h4.002a.5.5 0 01.471.666L8.086 20a1.5 1.5 0 002.475 1.56l9-9A1.5 1.5 0 0018.5 10h-3.997a.5.5 0 01-.472-.667z",
        /* 154 anchor */ "M12 6v16 M19 13l 2-1a9 9 0 0 1-18 0l2 1 M9 11h6 M10 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z",
        /* 155 paw-print */ "M9 4a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M16 8a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M18 16a2 2 0 1 0 4 0a2 2 0 1 0 -4 0Z M9 10a5 5 0 0 1 5 5v3.5a3.5 3.5 0 0 1-6.84 1.045Q6.52 17.48 4.46 16.84A3.5 3.5 0 0 1 5.5 10Z",
};

// Official @untitledui/icons@0.0.23 SVG stroke paths (viewBox 0 0 24 24):
// 0=SearchMd, 1=Plus, 2=XClose, 3=Settings01, 4=Moon01, 5=Sun,
// 6=LayoutLeft, 7=LayoutRight, 8=ChevronDown, 9=ChevronUp,
// 10=ChevronSelectorVertical, 11=ArrowUp, 12=Copy01, 13=Check,
// 14=Bell01, 15=Palette, 16=InfoCircle, 17=Columns02
static void draw_cg_ui_icon(CGContextRef ctx, int32_t icon_id, CGFloat s) {
    CGFloat sw = 1.9;
    if (icon_id >= DIRI_PROJECT_GLYPH_BASE && icon_id < DIRI_PROJECT_GLYPH_BASE + DIRI_PROJECT_GLYPH_COUNT) {
        draw_svg_stroke_paths(ctx, s, &k_project_glyphs[icon_id - DIRI_PROJECT_GLYPH_BASE], 1, sw);
        return;
    }
    switch (icon_id) {
        case 0: { // SearchMd
            static const char *const p[] = {
                "m21 21-4.35-4.35M19 11a8 8 0 1 1-16 0 8 8 0 0 1 16 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 1: { // Plus
            static const char *const p[] = { "M12 5v14m-7-7h14" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 2: { // XClose
            static const char *const p[] = { "M18 6 6 18M6 6l12 12" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 3: { // Settings01
            static const char *const p[] = {
                "M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6Z",
                "M18.727 14.727a1.5 1.5 0 0 0 .3 1.655l.055.054a1.816 1.816 0 0 1 0 2.573 1.818 1.818 0 0 1-2.573 0l-.055-.055a1.5 1.5 0 0 0-1.654-.3 1.5 1.5 0 0 0-.91 1.373v.155a1.818 1.818 0 1 1-3.636 0V20.1a1.5 1.5 0 0 0-.981-1.373 1.5 1.5 0 0 0-1.655.3l-.054.055a1.818 1.818 0 0 1-3.106-1.287 1.818 1.818 0 0 1 .533-1.286l.054-.055a1.5 1.5 0 0 0 .3-1.654 1.5 1.5 0 0 0-1.372-.91h-.155a1.818 1.818 0 1 1 0-3.636H3.9a1.5 1.5 0 0 0 1.373-.981 1.5 1.5 0 0 0-.3-1.655l-.055-.054A1.818 1.818 0 1 1 7.491 4.99l.054.054a1.5 1.5 0 0 0 1.655.3h.073a1.5 1.5 0 0 0 .909-1.372v-.155a1.818 1.818 0 0 1 3.636 0V3.9a1.499 1.499 0 0 0 .91 1.373 1.5 1.5 0 0 0 1.654-.3l.054-.055a1.817 1.817 0 0 1 2.573 0 1.819 1.819 0 0 1 0 2.573l-.055.054a1.5 1.5 0 0 0-.3 1.655v.073a1.5 1.5 0 0 0 1.373.909h.155a1.818 1.818 0 0 1 0 3.636H20.1a1.499 1.499 0 0 0-1.373.91Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.75);
            break;
        }
        case 4: { // Moon01
            static const char *const p[] = {
                "M22 15.844a10.424 10.424 0 0 1-4.306.925c-5.779 0-10.463-4.684-10.463-10.462 0-1.536.33-2.994.925-4.307A10.464 10.464 0 0 0 2 11.538C2 17.316 6.684 22 12.462 22c4.243 0 7.896-2.526 9.538-6.156Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 5: { // Sun
            static const char *const p[] = {
                "M12 2v2m0 16v2M4 12H2m4.314-5.686L4.9 4.9m12.786 1.414L19.1 4.9M6.314 17.69 4.9 19.104m12.786-1.414 1.414 1.414M22 12h-2m-3 0a5 5 0 1 1-10 0 5 5 0 0 1 10 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 6: { // LayoutLeft
            static const char *const p[] = {
                "M9 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 7: { // LayoutRight
            static const char *const p[] = {
                "M15 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 8: { // ChevronDown
            static const char *const p[] = { "m6 9 6 6 6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 9: { // ChevronUp
            static const char *const p[] = { "m18 15-6-6-6 6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 10: { // ChevronSelectorVertical
            static const char *const p[] = { "m7 15 5 5 5-5M7 9l5-5 5 5" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 11: { // ArrowUp
            static const char *const p[] = { "M12 19V5m0 0-7 7m7-7 7 7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 12: { // Copy01
            static const char *const p[] = {
                "M5 15c-.932 0-1.398 0-1.765-.152a2 2 0 0 1-1.083-1.083C2 13.398 2 12.932 2 12V5.2c0-1.12 0-1.68.218-2.108a2 2 0 0 1 .874-.874C3.52 2 4.08 2 5.2 2H12c.932 0 1.398 0 1.765.152a2 2 0 0 1 1.083 1.083C15 3.602 15 4.068 15 5m-2.8 17h6.6c1.12 0 1.68 0 2.108-.218a2 2 0 0 0 .874-.874C22 20.48 22 19.92 22 18.8v-6.6c0-1.12 0-1.68-.218-2.108a2 2 0 0 0-.874-.874C20.48 9 19.92 9 18.8 9h-6.6c-1.12 0-1.68 0-2.108.218a2 2 0 0 0-.874.874C9 10.52 9 11.08 9 12.2v6.6c0 1.12 0 1.68.218 2.108a2 2 0 0 0 .874.874C10.52 22 11.08 22 12.2 22Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 13: { // Check
            static const char *const p[] = { "M20 6 9 17l-5-5" };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.1);
            break;
        }
        case 14: { // Bell01
            static const char *const p[] = {
                "M9.354 21c.705.622 1.632 1 2.646 1s1.94-.378 2.646-1M18 8A6 6 0 1 0 6 8c0 3.09-.78 5.206-1.65 6.605-.735 1.18-1.102 1.771-1.089 1.936.015.182.054.252.2.36.133.099.732.099 1.928.099H18.61c1.196 0 1.795 0 1.927-.098.147-.11.186-.179.2-.361.014-.165-.353-.755-1.088-1.936C18.78 13.206 18 11.09 18 8Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 15: { // Palette
            static const char *const p[] = {
                "M2 12c0 5.523 4.477 10 10 10a3 3 0 0 0 3-3v-.5c0-.464 0-.697.026-.892a3 3 0 0 1 2.582-2.582c.195-.026.428-.026.892-.026h.5a3 3 0 0 0 3-3c0-5.523-4.477-10-10-10S2 6.477 2 12Z",
                "M7 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm9-4a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm-6-1a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.8);
            break;
        }
        case 16: { // InfoCircle
            static const char *const p[] = {
                "M12 16v-4m0-4h.01M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 17: { // Columns02
            static const char *const p[] = {
                "M12 3v18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 18: { // TerminalSquare
            static const char *const p[] = {
                "m7 15 3-3-3-3m6 6h4m-9.2 6h8.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C21 18.72 21 17.88 21 16.2V7.8c0-1.68 0-2.52-.327-3.162a3 3 0 0 0-1.311-1.311C18.72 3 17.88 3 16.2 3H7.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C3 5.28 3 6.12 3 7.8v8.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C5.28 21 6.12 21 7.8 21Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 19: { // MessageChatCircle
            static const char *const p[] = {
                "M6.094 11.229A8.01 8.01 0 0 1 6 10c0-4.418 3.605-8 8.053-8 4.447 0 8.052 3.582 8.052 8a7.94 7.94 0 0 1-.52 2.835c-.07.182-.105.274-.12.345a.897.897 0 0 0-.024.194c-.002.073.008.153.028.314l.403 3.27c.043.355.065.532.006.66a.5.5 0 0 1-.257.252c-.13.055-.306.03-.66-.022l-3.184-.467c-.167-.024-.25-.037-.326-.036a.898.898 0 0 0-.2.021 2.989 2.989 0 0 0-.358.122 8.174 8.174 0 0 1-4.07.42M7.632 22C10.597 22 13 19.538 13 16.5S10.597 11 7.632 11c-2.965 0-5.369 2.462-5.369 5.5 0 .61.097 1.198.277 1.747.075.232.113.348.126.427.013.083.015.13.01.213-.005.08-.025.17-.065.351L2 22l2.995-.409c.163-.022.245-.034.316-.033.076 0 .115.005.19.02.07.013.173.05.381.123a5.246 5.246 0 0 0 1.75.299Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 20: { // File06
            static const char *const p[] = {
                "M14 2.27V6.4c0 .56 0 .84.109 1.054a1 1 0 0 0 .437.437c.214.11.494.11 1.054.11h4.13M16 13H8m8 4H8m2-8H8m6-7H8.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C4 4.28 4 5.12 4 6.8v10.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C6.28 22 7.12 22 8.8 22h6.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C20 19.72 20 18.88 20 17.2V8l-6-6Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 21: { // Globe02
            static const char *const p[] = {
                "M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10m0-20a15.3 15.3 0 0 0-4 10 15.3 15.3 0 0 0 4 10m0-20C6.477 2 2 6.477 2 12s4.477 10 10 10m0-20c5.523 0 10 4.477 10 10s-4.477 10-10 10M2.5 9h19m-19 6h19"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 22: { // Folder
            static const char *const p[] = {
                "m13 7-1.116-2.231c-.32-.642-.481-.963-.72-1.198a2 2 0 0 0-.748-.462C10.1 3 9.74 3 9.022 3H5.2c-1.12 0-1.68 0-2.108.218a2 2 0 0 0-.874.874C2 4.52 2 5.08 2 6.2V7m0 0h15.2c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C22 9.28 22 10.12 22 11.8v4.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C19.72 21 18.88 21 17.2 21H6.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C2 18.72 2 17.88 2 16.2V7Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 23: { // DotsHorizontal
            static const char *const p[] = {
                "M12 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Zm7 0a1 1 0 1 0 0-2 1 1 0 0 0 0 2ZM5 13a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 24: { // GitBranch02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M6 3v12m0 0a3 3 0 1 0 3 3m-3-3a3 3 0 0 1 3 3m9-9a3 3 0 1 0 0-6 3 3 0 0 0 0 6Zm0 0a9 9 0 0 1-9 9"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 25: { // SwitchHorizontal01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M20 17H4m0 0 4-4m-4 4 4 4M4 7h16m0 0-4-4m4 4-4 4"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 26: { // Pin02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M8.377 15.616 2.72 21.273m8.974-14.631-1.56 1.56a2.1 2.1 0 0 1-.264.242 1 1 0 0 1-.207.111c-.082.032-.17.05-.347.085l-3.665.733c-.952.19-1.428.286-1.65.537a1 1 0 0 0-.243.8c.046.333.39.677 1.076 1.363l7.086 7.086c.686.687 1.03 1.03 1.362 1.076a1 1 0 0 0 .801-.242c.251-.223.346-.7.537-1.651l.733-3.665a2.11 2.11 0 0 1 .085-.347.997.997 0 0 1 .11-.207c.051-.072.115-.136.242-.263l1.561-1.561c.082-.082.122-.122.167-.158.04-.031.082-.06.126-.085.05-.029.103-.051.208-.097l2.495-1.069c.727-.312 1.091-.467 1.256-.72a1 1 0 0 0 .144-.747c-.06-.295-.34-.575-.9-1.135l-5.142-5.143c-.56-.56-.84-.84-1.135-.9a1 1 0 0 0-.748.145c-.252.165-.407.529-.72 1.256l-1.068 2.495a2.096 2.096 0 0 1-.097.208.998.998 0 0 1-.085.126 2.065 2.065 0 0 1-.158.167Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 27: { // Archive (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M4 7.997a2.295 2.295 0 0 1-.39-.035A2 2 0 0 1 2.038 6.39C2 6.197 2 5.965 2 5.5s0-.697.038-.89A2 2 0 0 1 3.61 3.038C3.803 3 4.035 3 4.5 3h15c.465 0 .697 0 .89.038a2 2 0 0 1 1.572 1.572c.038.193.038.425.038.89s0 .697-.038.89a2 2 0 0 1-1.572 1.572c-.107.02-.226.03-.39.035M10 13h4M4 8h16v8.2c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C17.72 21 16.88 21 15.2 21H8.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C4 18.72 4 17.88 4 16.2V8Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.85);
            break;
        }
        case 28: { // ArrowLeft (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M19 12H5m0 0 7 7m-7-7 7-7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 29: { // ArrowRight (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M5 12h14m0 0-7-7m7 7-7 7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 30: { // RefreshCw01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 3v5h-5",
                "M3 21v-5h5",
                "M22 10s-2.005-2.732-3.32-4.047c-1.316-1.316-3.143-2.053-5.03-2.053-3.91 0-7.147 3.012-7.55 6.89",
                "M2 14s2.005 2.732 3.32 4.047c1.316 1.316 3.143 2.053 5.03 2.053 3.91 0 7.147-3.012 7.55-6.89"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, 1.85);
            break;
        }
        case 31: { // LinkExternal01 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 9V3m0 0h-6m6 0-8 8",
                "M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.85);
            break;
        }
        case 32: { // ChevronRight (@untitledui/icons@0.0.23)
            static const char *const p[] = { "m9 18 6-6-6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 41: { // Calendar (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M21 10H3m13-8v4M8 2v4m-.2 16h8.4c1.68 0 2.52 0 3.162-.327a3 3 0 0 0 1.311-1.311C21 19.72 21 18.88 21 17.2V8.8c0-1.68 0-2.52-.327-3.162a3 3 0 0 0-1.311-1.311C18.72 4 17.88 4 16.2 4H7.8c-1.68 0-2.52 0-3.162.327a3 3 0 0 0-1.311 1.311C3 6.28 3 7.12 3 8.8v8.4c0 1.68 0 2.52.327 3.162a3 3 0 0 0 1.311 1.311C5.28 22 6.12 22 7.8 22Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 40: { // ChevronLeft (@untitledui/icons@0.0.23)
            static const char *const p[] = { "m15 18-6-6 6-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 33: { // Edit03 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M12 20h9M3 20h1.675c.489 0 .733 0 .964-.055.204-.05.399-.13.578-.24.201-.123.374-.296.72-.642L19.5 6.5a2.121 2.121 0 0 0-3-3L3.937 16.063c-.346.346-.519.519-.642.72a2 2 0 0 0-.24.578c-.055.23-.055.475-.055.965V20Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 34: { // Lightbulb02 (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M10 17.659V20a2 2 0 1 0 4 0v-2.341M12 2v1m-9 9H2m3.5-6.5-.6-.6m13.6.6.6-.6M22 12h-1m-3 0a6 6 0 1 1-12 0 6 6 0 0 1 12 0Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 35: { // AlertCircle (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M12 8v4m0 4h.01M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 36: { // Microphone (7x12.5 capsule, open cradle arc, stem + foot)
            static const char *const p[] = {
                "M8.5 5.75a3.5 3.5 0 0 1 7 0v5.5a3.5 3.5 0 0 1-7 0Z",
                "M5 11a7 7 0 0 0 14 0M12 18v3.75M9 21.75h6"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.8);
            break;
        }
        case 37: { // VolumeMax (@untitledui/icons@0.0.23)
            static const char *const p[] = {
                "M16 7.5a5 5 0 0 1 0 9m3-11.5a9 9 0 0 1 0 14M11 5 6 9H3a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3l5 4V5Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        // Sidebar triage (sidebar_g.odin): Lucide clock / alarm-clock / alarm-clock-off / undo-2.
        case 60: { // Clock
            static const char *const p[] = { "M12 6v6l4 2", "M22 12c0 5.523-4.477 10-10 10S2 17.523 2 12 6.477 2 12 2s10 4.477 10 10Z" };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        case 61: { // AlarmClock
            static const char *const p[] = {
                "M20 13a8 8 0 1 1-16 0 8 8 0 0 1 16 0Z", "M12 9v4l2 2", "M5 3 2 6", "m22 6-3-3", "M6.38 18.7 4 21", "M17.64 18.67 20 21"
            };
            draw_svg_stroke_paths(ctx, s, p, 6, 2.0);
            break;
        }
        case 62: { // AlarmClockOff
            static const char *const p[] = {
                "M6.87 6.87a8 8 0 1 0 11.26 11.26", "M19.9 14.25a8 8 0 0 0-9.15-9.15", "m22 6-3-3", "M6.26 18.67 4 21", "m2 2 20 20", "M4 4 2 6"
            };
            draw_svg_stroke_paths(ctx, s, p, 6, 2.0);
            break;
        }
        case 63: { // Undo2
            static const char *const p[] = { "M9 14 4 9l5-5", "M4 9h10.5a5.5 5.5 0 0 1 5.5 5.5 5.5 5.5 0 0 1-5.5 5.5H11" };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        case 64: { // FilterLines (@untitledui/icons@0.0.23): sidebar project scope button
            static const char *const p[] = { "M6 12h12M3 6h18M9 18h6" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 70: { // TextQuote (lucide geometry): reply / quote into composer
            static const char *const p[] = { "M17 6H3M21 12H8M21 18H8M3 12v6" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 71: { // ListPlus (lucide geometry): queue the draft while the agent works
            static const char *const p[] = { "M11 12H3", "M16 6H3", "M16 18H3", "M18 9v6", "M21 12h-6" };
            draw_svg_stroke_paths(ctx, s, p, 5, 2.0);
            break;
        }
        case 72: { // CornerUpRight (lucide geometry): steer the draft into the running turn
            static const char *const p[] = { "m15 14 5-5-5-5", "M4 20v-7a4 4 0 0 1 4-4h12" };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        // Terminal program glyphs (lucide geometry): terminal_names.odin
        case 80: { // Server: ssh / mosh
            static const char *const p[] = {
                "M4 2h16a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2Z",
                "M4 14h16a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-4a2 2 0 0 1 2-2Z",
                "M6 6h.01M6 18h.01"
            };
            draw_svg_stroke_paths(ctx, s, p, 3, 1.9);
            break;
        }
        case 81: { // Hexagon: node / npm / pnpm / bun
            static const char *const p[] = {
                "M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 82: { // Code: python / REPLs / databases
            static const char *const p[] = { "m16 18 6-6-6-6", "m8 6-6 6 6 6" };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 83: { // Package: build tools / containers
            static const char *const p[] = {
                "M11 21.73a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73Z",
                "M12 22V12",
                "m3.3 7 7.7 4.73a2 2 0 0 0 2 0L20.7 7",
                "m7.5 4.27 9 5.15"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, 1.9);
            break;
        }
        case 84: { // Activity: htop / btop / top
            static const char *const p[] = { "M22 12h-4l-3 9L9 3l-3 9H2" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 85: { // BookOpen: less / man
            static const char *const p[] = {
                "M12 7v14",
                "M3 18a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h5a4 4 0 0 1 4 4 4 4 0 0 1 4-4h5a1 1 0 0 1 1 1v13a1 1 0 0 1-1 1h-6a3 3 0 0 0-3 3 3 3 0 0 0-3-3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 86: { // Laptop (lucide geometry): "This Mac" in the machine chip / filter
            static const char *const p[] = {
                "M20 16V7a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v9m16 0H4m16 0 1.28 2.55a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45L4 16"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.0);
            break;
        }
        case 87: { // MousePointer2 (lucide geometry)
            static const char *const p[] = {
                "M4.037 4.688a.495.495 0 0 1 .651-.651l16 6.5a.5.5 0 0 1-.063.947l-6.124 1.58a2 2 0 0 0-1.438 1.435l-1.579 6.126a.5.5 0 0 1-.947.063Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.0);
            break;
        }
        case 38: { // ArrowDown (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M12 5v14m0 0 7-7m-7 7-7-7" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 89: { // Keyboard (lucide geometry): Settings › Keyboard
            static const char *const p[] = {
                "M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z",
                "M6 8h.01 M10 8h.01 M14 8h.01 M18 8h.01 M8 12h.01 M12 12h.01 M16 12h.01 M7 16h10"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 2.0);
            break;
        }
        case 90: { // Grid01 (@untitledui/icons): Canvas overview toggle in sidebar header
            static const char *const p[] = {
                "M4.5 3h4A1.5 1.5 0 0 1 10 4.5v4A1.5 1.5 0 0 1 8.5 10h-4A1.5 1.5 0 0 1 3 8.5v-4A1.5 1.5 0 0 1 4.5 3Z",
                "M15.5 3h4A1.5 1.5 0 0 1 21 4.5v4A1.5 1.5 0 0 1 19.5 10h-4A1.5 1.5 0 0 1 14 8.5v-4A1.5 1.5 0 0 1 15.5 3Z",
                "M4.5 14h4A1.5 1.5 0 0 1 10 15.5v4A1.5 1.5 0 0 1 8.5 21h-4A1.5 1.5 0 0 1 3 19.5v-4A1.5 1.5 0 0 1 4.5 14Z",
                "M15.5 14h4A1.5 1.5 0 0 1 21 15.5v4A1.5 1.5 0 0 1 19.5 21h-4A1.5 1.5 0 0 1 14 19.5v-4A1.5 1.5 0 0 1 15.5 14Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, sw);
            break;
        }
        case 91: { // SquareMousePointer (lucide geometry): Pick element in browser
            static const char *const p[] = {
                "M12.034 12.681a.498.498 0 0 1 .647-.647l9 3.5a.5.5 0 0 1-.033.943l-3.444 1.068a1 1 0 0 0-.66.66l-1.067 3.443a.5.5 0 0 1-.943.033z",
                "M21 11V5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h6"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 92: { // Scan (lucide geometry): Annotate region in browser
            static const char *const p[] = {
                "M3 7V5a2 2 0 0 1 2-2h2",
                "M17 3h2a2 2 0 0 1 2 2v2",
                "M21 17v2a2 2 0 0 1-2 2h-2",
                "M7 21H5a2 2 0 0 1-2-2v-2",
                "M8 12h8",
                "M12 8v8"
            };
            draw_svg_stroke_paths(ctx, s, p, 6, 1.9);
            break;
        }
        case 93: { // Monitor (lucide geometry): Fill viewport
            static const char *const p[] = {
                "M4 3h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z",
                "M8 21h8",
                "M12 17v4"
            };
            draw_svg_stroke_paths(ctx, s, p, 3, 1.9);
            break;
        }
        case 94: { // Smartphone (lucide geometry): Mobile viewport
            static const char *const p[] = {
                "M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z",
                "M12 18h.01"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 95: { // Tablet (lucide geometry): Tablet viewport
            static const char *const p[] = {
                "M6 2h12a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z",
                "M12 18h.01"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 96: { // RotateCw (lucide geometry): Rotate viewport orientation
            static const char *const p[] = {
                "M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8",
                "M21 3v5h-5"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 98: { // LayoutTop
            static const char *const p[] = {
                "M3 9h18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 99: { // LayoutBottom
            static const char *const p[] = {
                "M3 15h18M7.8 3h8.4c1.68 0 2.52 0 3.162.327a3 3 0 0 1 1.311 1.311C21 5.28 21 6.12 21 7.8v8.4c0 1.68 0 2.52-.327 3.162a3 3 0 0 1-1.311 1.311C18.72 21 17.88 21 16.2 21H7.8c-1.68 0-2.52 0-3.162-.327a3 3 0 0 1-1.311-1.311C3 18.72 3 17.88 3 16.2V7.8c0-1.68 0-2.52.327-3.162a3 3 0 0 1 1.311-1.311C5.28 3 6.12 3 7.8 3Z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
        case 160: { // KeyRound (lucide geometry): Secret API key chip
            static const char *const p[] = {
                "M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z",
                "M16.5 7.5m-1 0a1 1 0 1 0 2 0a1 1 0 1 0 -2 0"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, sw);
            break;
        }
        case 161: { // Lock (lucide geometry): Secure secret to file
            static const char *const p[] = {
                "M5 11h14a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2z",
                "M7 11V7a5 5 0 0 1 10 0v4"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, sw);
            break;
        }
        case 162: { // Eye (lucide geometry): Reveal secret value
            static const char *const p[] = {
                "M2.062 12.348a1 1 0 0 1 0-.696 10.75 10.75 0 0 1 19.876 0 1 1 0 0 1 0 .696 10.75 10.75 0 0 1-19.876 0z",
                "M12 12m-3 0a3 3 0 1 0 6 0a3 3 0 1 0 -6 0"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, sw);
            break;
        }
        case 163: { // EyeOff (lucide geometry): Hide / Privacy mode
            static const char *const p[] = {
                "M10.733 5.076a10.744 10.744 0 0 1 11.205 6.575 1 1 0 0 1 0 .696 10.747 10.747 0 0 1-1.444 2.49",
                "M14.084 14.158a3 3 0 0 1-4.242-4.242",
                "M17.479 17.499a10.75 10.75 0 0 1-15.417-5.151 1 1 0 0 1 0-.696 10.75 10.75 0 0 1 4.446-5.143",
                "M2 2l20 20"
            };
            draw_svg_stroke_paths(ctx, s, p, 4, sw);
            break;
        }
        // Marking up a page in the browser (browser_annotate.odin), lucide geometry
        case 164: { // Pen
            static const char *const p[] = {
                "M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 165: { // Rectangle
            static const char *const p[] = {
                "M4 5h16a1.5 1.5 0 0 1 1.5 1.5v11a1.5 1.5 0 0 1-1.5 1.5H4a1.5 1.5 0 0 1-1.5-1.5v-11A1.5 1.5 0 0 1 4 5z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 166: { // Arrow up right
            static const char *const p[] = {
                "M7 7h10v10",
                "M7 17 17 7"
            };
            draw_svg_stroke_paths(ctx, s, p, 2, 1.9);
            break;
        }
        case 167: { // Type
            static const char *const p[] = {
                "M4 7V5a1 1 0 0 1 1-1h14a1 1 0 0 1 1 1v2",
                "M9 20h6",
                "M12 4v16"
            };
            draw_svg_stroke_paths(ctx, s, p, 3, 1.9);
            break;
        }
        case 168: { // Trash
            static const char *const p[] = {
                "M3 6h18",
                "M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6",
                "M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"
            };
            draw_svg_stroke_paths(ctx, s, p, 3, 1.9);
            break;
        }
        case 169: { // Maximize01 (@untitledui/icons@0.0.23)
            static const char *const p[] = { "m14 10 7-7m0 0h-6m6 0v6m-11 5-7 7m0 0h6m-6 0v-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 170: { // VolumeX (@untitledui/icons@0.0.23), with VolumeMax's speaker
            static const char *const p[] = { "m22 9-6 6m0-6 6 6M11 5 6 9H3a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3l5 4V5Z" };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.8);
            break;
        }
        case 97: { // Square (lucide geometry): Stop running dev server
            static const char *const p[] = {
                "M6 6h12a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1z"
            };
            draw_svg_stroke_paths(ctx, s, p, 1, 1.9);
            break;
        }
        case 88: { // Windows' close button: ten pixels corner to corner, one pixel thick
            static const char *const p[] = { "M1 1 23 23M23 1 1 23" };
            draw_svg_stroke_paths(ctx, s, p, 1, 2.2);
            break;
        }
        default: { // 39: BarChart01 (@untitledui/icons@0.0.23)
            static const char *const p[] = { "M18 20V10m-6 10V4M6 20v-6" };
            draw_svg_stroke_paths(ctx, s, p, 1, sw);
            break;
        }
    }
}

static void draw_cg_agent_logo(CGContextRef ctx, int32_t logo_id, CGFloat s) {
    // Exact official brand SVG path data (LobeHub / Simple Icons / pi.dev / opencode.ai)
    switch (logo_id) {
        case 0: {
            // Claude — official Anthropic / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 1: {
            // OpenAI / Codex — official LobeHub / Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 2: {
            // Pi — official pi.dev favicon SVG (viewBox 0 0 560 560)
            static const char *const p[] = {
                "M420 280H280V140H0V0H420V280Z",
                "M560 560H420V280H560V560Z",
                "M140 560H0V140H140V280H280V420H140V560Z"
            };
            draw_svg_paths(ctx, s, 560.0, 560.0, p, 3, false);
            break;
        }
        case 3: {
            // Google Gemini — official LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M20.616 10.835a14.147 14.147 0 01-4.45-3.001 14.111 14.111 0 01-3.678-6.452.503.503 0 00-.975 0 14.134 14.134 0 01-3.679 6.452 14.155 14.155 0 01-4.45 3.001c-.65.28-1.318.505-2.002.678a.502.502 0 000 .975c.684.172 1.35.397 2.002.677a14.147 14.147 0 014.45 3.001 14.112 14.112 0 013.679 6.453.502.502 0 00.975 0c.172-.685.397-1.351.677-2.003a14.145 14.145 0 013.001-4.45 14.113 14.113 0 016.453-3.678.503.503 0 000-.975 13.245 13.245 0 01-2.003-.678z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 4: {
            // OpenCode — official opencode.ai / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M16 6H8v12h8V6zm4 16H4V2h16v20z",
                "M15 11H9v7h6v-7z"
            };
            // Render outer frame solid + inner core at 50% opacity (matching opencode-logo-dark.svg!)
            draw_svg_paths(ctx, s, 24.0, 24.0, &p[0], 1, true);
            CGContextSaveGState(ctx);
            CGContextSetAlpha(ctx, 0.45);
            draw_svg_paths(ctx, s, 24.0, 24.0, &p[1], 1, false);
            CGContextRestoreGState(ctx);
            break;
        }
        case 5: {
            // Cursor / Aider — official Cursor LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M22.106 5.68L12.5.135a.998.998 0 00-.998 0L1.893 5.68a.84.84 0 00-.419.726v11.186c0 .3.16.577.42.727l9.607 5.547a.999.999 0 00.998 0l9.608-5.547a.84.84 0 00.42-.727V6.407a.84.84 0 00-.42-.726zm-.603 1.176L12.228 22.92c-.063.108-.228.064-.228-.061V12.34a.59.59 0 00-.295-.51l-9.11-5.26c-.107-.062-.063-.228.062-.228h18.55c.264 0 .428.286.296.514z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 6: {
            // Amp — official Sourcegraph Amp / LobeHub SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M15.087 23.18L12.03 24l-2.097-7.823-5.738 5.738-2.251-2.251 5.718-5.719-7.769-2.082.82-3.057 11.294 3.08 3.08 11.295z",
                "M19.505 18.762l-3.057.82-2.564-9.573-9.572-2.564.819-3.057 11.295 3.079 3.08 11.295z",
                "M23.893 14.374l-3.057.82-2.565-9.572L8.7 3.057 9.52 0l11.295 3.08 3.079 11.294z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 3, true);
            break;
        }
        case 7: {
            // GitHub — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M12 .297c-6.63 0-12 5.373-12 12 0 5.303 3.438 9.8 8.205 11.385.6.113.82-.258.82-.577 0-.285-.01-1.04-.015-2.04-3.338.724-4.042-1.61-4.042-1.61C4.422 18.07 3.633 17.7 3.633 17.7c-1.087-.744.084-.729.084-.729 1.205.084 1.838 1.236 1.838 1.236 1.07 1.835 2.809 1.305 3.495.998.108-.776.417-1.305.76-1.605-2.665-.3-5.466-1.332-5.466-5.93 0-1.31.465-2.38 1.235-3.22-.135-.303-.54-1.523.105-3.176 0 0 1.005-.322 3.3 1.23.96-.267 1.98-.399 3-.405 1.02.006 2.04.138 3 .405 2.28-1.552 3.285-1.23 3.285-1.23.645 1.653.24 2.873.12 3.176.765.84 1.23 1.91 1.23 3.22 0 4.61-2.805 5.625-5.475 5.92.42.36.81 1.096.81 2.22 0 1.606-.015 2.896-.015 3.286 0 .315.21.69.825.57C20.565 22.092 24 17.592 24 12.297c0-6.627-5.373-12-12-12"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 8: {
            // Slack — official MDI/Brand SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M6 15a2 2 0 0 1-2 2a2 2 0 0 1-2-2a2 2 0 0 1 2-2h2zm1 0a2 2 0 0 1 2-2a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2a2 2 0 0 1-2-2zm2-8a2 2 0 0 1-2-2a2 2 0 0 1 2-2a2 2 0 0 1 2 2v2zm0 1a2 2 0 0 1 2 2a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2a2 2 0 0 1 2-2zm8 2a2 2 0 0 1 2-2a2 2 0 0 1 2 2a2 2 0 0 1-2 2h-2zm-1 0a2 2 0 0 1-2 2a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2a2 2 0 0 1 2 2zm-2 8a2 2 0 0 1 2 2a2 2 0 0 1-2 2a2 2 0 0 1-2-2v-2zm0-1a2 2 0 0 1-2-2a2 2 0 0 1 2-2h5a2 2 0 0 1 2 2a2 2 0 0 1-2 2z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        case 9: {
            // Linear — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M2.886 4.18A11.982 11.982 0 0 1 11.99 0C18.624 0 24 5.376 24 12.009c0 3.64-1.62 6.903-4.18 9.105L2.887 4.18ZM1.817 5.626l16.556 16.556c-.524.33-1.075.62-1.65.866L.951 7.277c.247-.575.537-1.126.866-1.65ZM.322 9.163l14.515 14.515c-.71.172-1.443.282-2.195.322L0 11.358a12 12 0 0 1 .322-2.195Zm-.17 4.862 9.823 9.824a12.02 12.02 0 0 1-9.824-9.824Z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 10: {
            // Notion — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M4.459 4.208c.746.606 1.026.56 2.428.466l13.215-.793c.28 0 .047-.28-.046-.326L17.86 1.968c-.42-.326-.981-.7-2.055-.607L3.01 2.295c-.466.046-.56.28-.374.466zm.793 3.08v13.904c0 .747.373 1.027 1.214.98l14.523-.84c.841-.046.935-.56.935-1.167V6.354c0-.606-.233-.933-.748-.887l-15.177.887c-.56.047-.747.327-.747.933zm14.337.745c.093.42 0 .84-.42.888l-.7.14v10.264c-.608.327-1.168.514-1.635.514-.748 0-.935-.234-1.495-.933l-4.577-7.186v6.952L12.21 19s0 .84-1.168.84l-3.222.186c-.093-.186 0-.653.327-.746l.84-.233V9.854L7.822 9.76c-.094-.42.14-1.026.793-1.073l3.456-.233 4.764 7.279v-6.44l-1.215-.139c-.093-.514.28-.887.747-.933zM1.936 1.035l13.31-.98c1.634-.14 2.055-.047 3.082.7l4.249 2.986c.7.513.934.653.934 1.213v16.378c0 1.026-.373 1.634-1.68 1.726l-15.458.934c-.98.047-1.448-.093-1.962-.747l-3.129-4.06c-.56-.747-.793-1.306-.793-1.96V2.667c0-.839.374-1.54 1.447-1.632z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 11: {
            // Figma — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M15.852 8.981h-4.588V0h4.588c2.476 0 4.49 2.014 4.49 4.49s-2.014 4.491-4.49 4.491zM12.735 7.51h3.117c1.665 0 3.019-1.355 3.019-3.019s-1.355-3.019-3.019-3.019h-3.117V7.51zm0 1.471H8.148c-2.476 0-4.49-2.014-4.49-4.49S5.672 0 8.148 0h4.588v8.981zm-4.587-7.51c-1.665 0-3.019 1.355-3.019 3.019s1.354 3.02 3.019 3.02h3.117V1.471H8.148zm4.587 15.019H8.148c-2.476 0-4.49-2.014-4.49-4.49s2.014-4.49 4.49-4.49h4.588v8.98zM8.148 8.981c-1.665 0-3.019 1.355-3.019 3.019s1.355 3.019 3.019 3.019h3.117V8.981H8.148zM8.172 24c-2.489 0-4.515-2.014-4.515-4.49s2.014-4.49 4.49-4.49h4.588v4.441c0 2.503-2.047 4.539-4.563 4.539zm-.024-7.51a3.023 3.023 0 0 0-3.019 3.019c0 1.665 1.365 3.019 3.044 3.019 1.705 0 3.093-1.376 3.093-3.068v-2.97H8.148zm7.704 0h-.098c-2.476 0-4.49-2.014-4.49-4.49s2.014-4.49 4.49-4.49h.098c2.476 0 4.49 2.014 4.49 4.49s-2.014 4.49-4.49 4.49zm-.097-7.509c-1.665 0-3.019 1.355-3.019 3.019s1.355 3.019 3.019 3.019h.098c1.665 0 3.019-1.355 3.019-3.019s-1.355-3.019-3.019-3.019h-.098z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, true);
            break;
        }
        case 13: {
            // Sentry — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M13.91 2.505c-.873-1.448-2.972-1.448-3.844 0L6.904 7.92a15.478 15.478 0 0 1 8.53 12.811h-2.221A13.301 13.301 0 0 0 5.784 9.814l-2.926 5.06a7.65 7.65 0 0 1 4.435 5.848H2.194a.365.365 0 0 1-.298-.534l1.413-2.402a5.16 5.16 0 0 0-1.614-.913L.296 19.275a2.182 2.182 0 0 0 .812 2.999 2.24 2.24 0 0 0 1.086.288h6.983a9.322 9.322 0 0 0-3.845-8.318l1.11-1.922a11.47 11.47 0 0 1 4.95 10.24h5.915a17.242 17.242 0 0 0-7.885-15.28l2.244-3.845a.37.37 0 0 1 .504-.13c.255.14 9.75 16.708 9.928 16.9a.365.365 0 0 1-.327.543h-2.287c.029.612.029 1.223 0 1.831h2.297a2.206 2.206 0 0 0 1.922-3.31z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        case 14: {
            // Git — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "M23.546 10.93L13.067.452c-.604-.603-1.582-.603-2.188 0L8.708 2.627l2.76 2.76c.645-.215 1.379-.07 1.889.441.516.515.658 1.258.438 1.9l2.658 2.66c.645-.223 1.387-.078 1.9.435.721.72.721 1.884 0 2.604-.719.719-1.881.719-2.6 0-.539-.541-.674-1.337-.404-1.996L12.86 8.955v6.525c.176.086.342.203.488.348.713.721.713 1.883 0 2.6-.719.721-1.889.721-2.609 0-.719-.719-.719-1.879 0-2.598.182-.18.387-.316.605-.406V8.835c-.217-.091-.424-.222-.6-.401-.545-.545-.676-1.342-.396-2.009L7.636 3.7.45 10.881c-.6.605-.6 1.584 0 2.189l10.48 10.477c.604.604 1.582.604 2.186 0l10.43-10.43c.605-.603.605-1.582 0-2.187"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
        case 15: {
            // Grok Build — official xAI Grok mark SVG (viewBox 0 0 16 16)
            static const char *const p[] = {
                "M0.58392448,14.9254204 L0.8326,14.66295 C2.004465,13.42985 3.1678,12.2082 2.45814,10.48105 C1.50813,8.1701 2.061355,5.4619 3.820575,3.70057 C5.6495,1.8709 8.3431,1.40957 10.59295,2.336505 C11.0907,2.52161 11.5245,2.785025 11.86295,3.02993 L9.98425,3.89849 C8.235,3.163775 6.23115,3.66355 5.0081,4.88809 C3.354105,6.5426 3.019895,9.4117 4.95835,11.2656 L-0.335,15.99995 C-0.066496,15.62975 0.2538896,15.275934 0.58392448,14.9254204 Z M14.0391,2.288155 L16.33165,0 L16.20795,0.172288 C14.4658,2.574355 13.6153,3.749045 14.29795,6.6879 C14.76445,8.68415 14.261,10.90255 12.63545,12.53005 C10.5861,14.58325 7.3066,15.0403 4.6059,13.19215 L6.48885,12.3193 C8.2125,12.99705 10.0983,12.69945 11.4536,11.34255 C12.80895,9.9856 13.1133,8.00925 12.4321,6.3647 C12.30265,6.05285 11.9144,5.97455 11.64275,6.1753 L6.102,10.27035 L14.0391,2.288155 Z"
            };
            draw_svg_paths(ctx, s, 16.0, 16.0, p, 1, false);
            break;
        }
        default: {
            // 12: Vercel — official Simple Icons SVG (viewBox 0 0 24 24)
            static const char *const p[] = {
                "m12 1.608 12 20.784H0Z"
            };
            draw_svg_paths(ctx, s, 24.0, 24.0, p, 1, false);
            break;
        }
    }
}

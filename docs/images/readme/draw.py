#!/usr/bin/env python3
"""Draws the README's SVGs: one ribbon of seven strands that runs down the page.

  python3 docs/images/readme/draw.py <InterVariable.ttf>     (needs fontTools)

How the pictures fit together on GitHub:
- GitHub swaps pictures for people who chose a theme by rewriting the whole media query, which loses any
  width in it. So nothing here depends on the theme, and the <source>s only ask about width and motion.
- The repository page's column is 838 px from a 1280 px window up, and 294 to 669 px below that. Every
  piece is drawn at its real size for the first (no suffix) and for a phone (-s), never stretched.
- A piece leaves its ribbon at its foot where the next one picks it up: LEFT from the left edge, or
  RIGHT from the right edge, in the same order. Floats put pieces beside real text.
- INSTALL and TAKE_PART are where GitHub puts the lines of text the strands lead to: 40 px apart.
- A piece is a little taller than the text beside it, so that the next one starts where it ends.
"""
import math, os, re, sys
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen

HERE = os.environ.get('OUT') or os.path.dirname(os.path.abspath(__file__))
EMBER = ['#ffb36b', '#ff8f5a', '#f2613d', '#e5455a', '#d93a6a', '#b0549a', '#8a78d8']
BIG = dict(pitch=9, w=5.6, left=257, right=64)
SMALL = dict(pitch=5.5, w=3.6, left=26, right=24)

font = instantiateVariableFont(TTFont(sys.argv[1]), dict(wght=690, opsz=32))
glyphs, cmap, EM = font.getGlyphSet(), font.getBestCmap(), font['head'].unitsPerEm

def words(text, x, y, size, fill, track=-.052):
    pen = SVGPathPen(glyphs, lambda v: f'{v:.1f}'.rstrip('0').rstrip('.')); k = size / EM; kern = {}
    for ch in text:
        g = cmap[ord(ch)]; glyphs[g].draw(TransformPen(pen, (k, 0, 0, -k, x, y))); x += glyphs[g].width * k + track * size
    return f'<path fill="{fill}" d="{pen.getCommands()}"/>'

def wide(text, size, track=-.052): return sum(glyphs[cmap[ord(c)]].width * size / EM + track * size for c in text) - track * size

def cubic(a, b, c, d, n=24):
    for i in range(1, n + 1):
        t = i / n; u = 1 - t
        yield tuple(u**3 * a[k] + 3 * u * u * t * b[k] + 3 * u * t * t * c[k] + t**3 * d[k] for k in (0, 1))

def centre(start, *segs):  # a line from points and (c1, c2, end) curves
    out = [start]
    for s in segs:
        if len(s) == 2: a = out[-1]; out += [(a[0] + (s[0] - a[0]) * i / 8, a[1] + (s[1] - a[1]) * i / 8) for i in range(1, 9)]
        else: out += list(cubic(out[-1], *s))
    return out

def offset(line, o):  # beside a line; o may change along it
    L = [0]
    for a, b in zip(line, line[1:]): L.append(L[-1] + math.dist(a, b))
    out = []
    for i, p in enumerate(line):
        a, b = line[max(0, i - 1)], line[min(len(line) - 1, i + 1)]; l = math.dist(a, b) or 1
        d = o(L[i] / L[-1]) if callable(o) else o
        out.append((p[0] + (b[1] - a[1]) / l * d, p[1] - (b[0] - a[0]) / l * d))
    return out

def d(pts, gap=11):  # through the points, as few curves as look the same
    keep = [pts[0]]
    for p in pts[1:-1]:
        if math.dist(p, keep[-1]) >= gap: keep.append(p)
    if math.dist(keep[-1], pts[-1]) < gap * .5 and len(keep) > 1: keep.pop()
    keep.append(pts[-1]); n = len(keep); f = lambda v: f'{v:.1f}'.rstrip('0').rstrip('.')
    s = f'M{f(keep[0][0])} {f(keep[0][1])}'
    for i in range(n - 1):
        a, b, c, e = keep[max(0, i - 1)], keep[i], keep[i + 1], keep[min(n - 1, i + 2)]
        s += 'C' + ' '.join(f(v) for v in (b[0] + (c[0] - a[0]) / 6, b[1] + (c[1] - a[1]) / 6, c[0] - (e[0] - b[0]) / 6, c[1] - (e[1] - b[1]) / 6, *c))
    return s

SPEED, EVERY = 110, 1100  # px a second; one bead in this many px of each strand
STYLE = (f'<style>.b{{stroke-dasharray:22 {EVERY - 22};animation:b {EVERY / SPEED:g}s linear infinite}}'
         f'@keyframes b{{to{{stroke-dashoffset:-{EVERY}}}}}@media(prefers-reduced-motion:reduce){{.b{{display:none}}}}#still:target~g .b{{display:none}}</style>')
gone = [0] * 7  # how far each strand has come down the page, so a bead that leaves one picture enters the next

def svg(name, w, h, strands, size, before='', after='', pane=None, skip=0):
    """strands: seven lists of points. A bright bead runs along each one now and then."""
    t = size['w']; defs = run = beads = ''
    for n, pts in enumerate(strands):
        defs += f'<path id="s{n}" d="{d(pts)}"/>'; run += f'<use href="#s{n}" stroke="{EMBER[n]}"/>'
        beads += f'<use class="b" href="#s{n}" stroke="{EMBER[n]}" style="animation-delay:{-((n * 419 - gone[n]) % EVERY) / SPEED:.2f}s"/>'
        gone[n] += sum(math.dist(a, b) for a, b in zip(pts, pts[1:])) + skip
    body = f'<g stroke-width="{t}">{run}</g><g stroke-width="{t + 2.6:.1f}">{beads}</g>'
    if pane:  # inside it the beads are white
        x, y, pw, ph, fill = pane; box = f'x="{x}" y="{y}" width="{pw}" height="{ph}"'
        before = f'<clipPath id="p"><rect {box}/></clipPath><rect {box} fill="{fill}"/>' + before
        body += f'<g clip-path="url(#p)" stroke-width="{t + .4:.1f}">' + re.sub('stroke="#\\w+"', 'stroke="#fff"', beads) + '</g>'
    open(f'{HERE}/{name}.svg', 'w').write(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">{STYLE}<g id="still"/><defs>{defs}</defs>{before}<g fill="none" stroke-linecap="round" stroke-linejoin="round">{body}</g>{after}</svg>\n')

O = range(-3, 4)
def bundle(line, size, flip=1): return [offset(line, o * size['pitch'] * flip) for o in O]

# ---- The top: the d of the icon, and the ribbon leaves the picture.
def dee(s, x, y, enter, exit, foot):
    """The d, its stem at x. It comes in at the top at enter and leaves straight down at exit."""
    q = lambda a, b: (x + (a - 640) * s, y + (b - 640) * s)
    stem = q(0, 520)[1] - 10; bend = max(8, min(stem, 110))
    return centre((enter, -4), (enter, 0), ((enter, bend * .55), (x, bend * .45), (x, bend)), (x, stem),
                  (q(646, 600), q(644, 640), q(632, 690)), (q(612, 790), q(520, 806), q(458, 792)), (q(356, 770), q(326, 676), q(342, 598)), (q(360, 512), q(452, 470), q(532, 492)),
                  (q(640, 522), (exit, q(0, 590)[1]), (exit, q(0, 740)[1])), (exit, foot))

def sweep(line, x, y0, y1):  # and then across to x, below the picture
    a = line[-1][0]; m = (y0 + y1) / 2
    return line[:-1] + centre((a, y0), ((a, m + 14), (x, m - 14), (x, y1)), (x, y1 + 8))

EVERY_AGENT, WALK = ['Every', 'agent,', 'fast.'], ['Walk', 'away.']
def title(lines, x, y, size, fill='#fff'): return ''.join(words(t, x, y + i * size * .9, size, fill) for i, t in enumerate(lines))

def hero():
    S = BIG; ink = '#0a0a0b'
    svg('hero', 838, 440, bundle(dee(.54, 214, 222, 214, S['left'], 444), S), S, after=title(EVERY_AGENT, 321, 138, 132), pane=(0, 0, 838, 400, ink))
    # For a column under 838 px: the same picture shrinks, and the ribbon crosses to the edge below it.
    svg('hero-m', 838, 520, bundle(sweep(dee(.54, 214, 222, 214, S['left'], 404), 44, 400, 516), S), S, after=title(EVERY_AGENT, 321, 138, 132), pane=(0, 0, 838, 400, ink))
    S = SMALL
    svg('hero-s', 324, 530, bundle(sweep(dee(.46, 258, 330, 258, 293, 444), S['left'], 440, 526), S), S, after=title(EVERY_AGENT, 13, 76, 72), pane=(0, 0, 324, 440, ink))

def turn(x0, y0, x1, y1, r):  # down, round a corner, along
    s = 1 if x1 > x0 else -1; r = min(r, abs(x1 - x0)); k = r * .45
    return centre((x0, y0), (x0, y1 - r), ((x0, y1 - k), (x0 + s * k, y1), (x0 + s * r, y1)), (x1, y1)) if abs(x1 - x0) > r + .5 else centre((x0, y0), (x0, y1 - r), ((x0, y1 - k), (x1 - s * k, y1), (x1, y1)))

def fan(name, w, h, lines, S, x, end):
    """The ribbon comes in at the top at x, and each strand goes to its own line of text at `end`."""
    out = []
    for n, o in enumerate(O):
        a = x + o * S['pitch']; y = lines[6 - n if end > x else n]
        out.append(turn(a, -4, end, y, min(44, abs(end - a) * .9)))
    svg(name, w, h, out, S)

def gather(name, w, h, lines, S, start, x):
    """Each strand leaves its line of text, and they are one ribbon again at the foot, at x."""
    out = []
    for n, o in enumerate(O):
        a = x + o * S['pitch']; y = lines[6 - n]; r = 50; k = r * .45
        out.append(centre((start, y), (a - r, y), ((a - k, y), (a, y + k), (a, y + r)), (a, h + 4)))
    svg(name, w, h, out, S, skip=0)

def part(name, w, h, S, x, a, b, skip):
    """One ribbon comes in and seven strands go out, from a to b."""
    out = []
    for n, o in enumerate(O):
        x0 = x + o * S['pitch']; x1 = a + (b - a) * n / 6
        out.append(centre((x0, -4), (x0, h * .12), ((x0, h * .62), (x1, h * .38), (x1, h * .88)), (x1, h + 4)))
    svg(name, w, h, out, S, skip=skip)

def run(name, w, h, S, xs, skip=0):
    """The ribbon goes down beside a text. xs: (x, y) it passes; each bend is an S."""
    pts = [(xs[0][0], -4)]; segs = []
    prev = (xs[0][0], -4)
    for x, y in xs[1:]:
        m = (prev[1] + y) / 2; segs.append(((prev[0], m), (x, m), (x, y))); prev = (x, y)
    segs.append((xs[-1][0], h + 4)); svg(name, w, h, bundle(centre(pts[0], *segs), S), S, skip=skip)

def bars():
    """What each thing takes, as lengths. From diri-odin/docs/bench.md, "On screen"."""
    B = [('Diri opens', 80), ('A chat opens', 32), ('A key is on screen', 25), ('A frame while scrolling', 8.3)]
    for name, W, H, x0, x1, y0, gap, t, big, bx, by in [('fast', 838, 320, 400, 806, 62, 66, 20, 132, 26, 140), ('fast-s', 324, 400, 20, 304, 178, 58, 15, 84, 16, 92)]:
        s = words('80 ms', bx, by, big, '#0a0a0a')
        if W > 400: s = words('80', bx - 4, 150, 168, '#0a0a0a') + words('ms', bx + 2, 284, 150, '#0a0a0a')
        for i, (label, ms) in enumerate(B):
            y = y0 + i * gap; s += words(f'{label}', x0, y - 9, t * .86, '#0a0a0a', -.02) + words(f'{ms} ms', x0 + wide(label, t * .86, -.02) + 9, y - 9, t * .86, '#0a0a0a', -.02)
            s += f'<rect x="{x0}" y="{y}" width="{(x1 - x0) * ms / 80:.1f}" height="{t * .9:.0f}" fill="#0a0a0a"/>'
        open(f'{HERE}/{name}.svg', 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}"><rect width="{W}" height="{H}" fill="#ff4b1f"/>{s}</svg>\n')

def phone(shot):
    """The last picture: the ribbon goes round an iPhone. shot is the app on one, 450 x 922."""
    import base64; data = base64.b64encode(open(shot, 'rb').read()).decode()
    for name, W, H, S, pw, px, py, q, size, wx, wy in [('phone', 838, 460, BIG, 212, 506, 44, (.84, 728, 236, 774, 774), 124, 24, 304), ('phone-s', 324, 480, SMALL, 166, 79, 160, (.66, 262, 322, 300, 300), 66, 15, 66)]:
        art = ''.join(f'<path d="{d(p)}"/>' for p in bundle(dee(*q, H + 4), S))
        ph, w = pw * 922 / 450, S['w']
        open(f'{HERE}/{name}.tmp.svg', 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}"><linearGradient id="g" x2="0" y2="1"><stop stop-color="#3c2f55"/><stop offset=".48" stop-color="#8a6f9a"/><stop offset="1" stop-color="#f0bfa6"/></linearGradient><rect width="{W}" height="{H}" fill="url(#g)"/><g fill="none" stroke="#fff" stroke-width="{w}" stroke-linecap="round">{art}</g>{title(WALK, wx, wy, size)}<image href="data:image/webp;base64,{data}" x="{px}" y="{py}" width="{pw}" height="{ph:.0f}"/></svg>')

# Where the seven lines of text are, from the top of the picture beside them.
INSTALL = TAKE_PART = [90 + i * 40 for i in range(7)]

if __name__ == '__main__':
    B, S = BIG, SMALL; r = 238 - B['right']; s = 56 - S['right']
    hero(); run('start', 310, 252, B, [(B['left'], 0)]); fan('install', 310, 392, INSTALL, B, B['left'], 307); gather('install-out', 238, 392, INSTALL, B, 4, r)
    run('page', 238, 332, B, [(r, 0)], 524); part('team', 238, 216, B, r, 14, 224, 524); run('speed', 238, 192, B, [(r, 0)], 320); run('away', 238, 216, B, [(r, 0)], 460)
    run('more', 130, 780, B, [(130 - B['right'], 0)]); fan('end', 690, 392, TAKE_PART, B, 690 - B['right'], 4)
    gone[:] = [0] * 7
    run('start-s', 62, 336, S, [(S['left'], 0)]); fan('install-s', 62, 392, INSTALL, S, S['left'], 59)
    run('page-s', 56, 500, S, [(s, 0)], 440); part('team-s', 56, 256, S, s, 6, 50, 440); run('speed-s', 56, 256, S, [(s, 0)], 400); run('away-s', 56, 256, S, [(s, 0)], 470)
    svg('end-s', 150, 392, [[(154 - i * 10, y) for i in range(15)] + [(4, y)] for y in TAKE_PART], S)
    run('page-m', 56, 380, S, [(s, 0)])
    bars(); open(f'{HERE}/none.svg', 'w').write('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>\n')
    if len(sys.argv) > 2: phone(sys.argv[2])

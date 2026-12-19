"""The ribbon: its seven colours and the geometry the README and the roadmap draw it with."""
import math

EMBER = ['#ffb36b', '#ff8f5a', '#f2613d', '#e5455a', '#d93a6a', '#b0549a', '#8a78d8']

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

#!/usr/bin/env python3
"""Draws the pictures in ROADMAP.md from its own words. Plain Python, nothing to install.

  python3 docs/images/roadmap/draw.py            after editing ROADMAP.md
  python3 docs/images/roadmap/draw.py --check    also asks GitHub (gh) which lines are out of date

Everything between "<!-- next -->" and "<!-- /next -->" is read from ROADMAP.md, and its pictures are
put back. An item is a heading, one line per step, then one last paragraph that says what it is for. What a step links to says
how far it is:
  Agents tick them off.                          shipped: the strand runs past it
  Agents redirect agents. [Follow](…/pull/12)    being worked on: the strand is drawing itself
  Send a to-do to an agent. [Vote](…/issues/9)   not started: the strand comes loose

There are seven strands. Each item has one, and the rest, the things Diri always does, run down the
whole page. In the first picture an item's strand stops as far round the d as its share of shipped steps.

GitHub shows this file in a column of 861 to 1012 px from a 1280 px window up, 478 to 913 px below
that and 294 to 477 px on a phone. Steps are 40 px apart if they fit on one line, so keep them short.
The big words are shapes in words.json. To change them: draw.py --words <InterVariable.ttf> (fontTools).
"""
import json, math, os, re, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, os.path.join(HERE, '..'))
from ribbon import EMBER, centre, d, offset

PAGE = os.path.join(HERE, '../../../ROADMAP.md'); INK = '#0a0a0b'
BIG = dict(pitch=9, w=5.6, x=60, gutter=330, rail=268, line=62)      # line: characters of a sentence that fit
SMALL = dict(pitch=5.5, w=3.6, x=25, gutter=54, rail=39, line=25)
MID = dict(SMALL, pitch=6.6, w=4.4, x=30)                                # SMALL, for a wide picture that GitHub shrinks by about a fifth
STEP, FIRST = 40, 90                                                  # where GitHub puts the steps
LONGEST = 30                                                          # characters of a step that fit on a phone
STYLE = ('<style>.b{stroke-dasharray:22 1078;animation:b 10s linear infinite}@keyframes b{to{stroke-dashoffset:-1100}}'
         '.n{stroke-dasharray:1;animation:n 5s cubic-bezier(.4,0,.2,1) infinite}@keyframes n{0%{stroke-dashoffset:1}70%,90%{stroke-dashoffset:0;opacity:1}100%{stroke-dashoffset:0;opacity:0}}'
         '#still:target~g .b{display:none}#still:target~g .n{animation:none;stroke-dashoffset:.45}'
         '@media(prefers-reduced-motion:reduce){.b{display:none}.n{animation:none;stroke-dashoffset:.45}}</style>')

def path(pts, n, w, extra=''): return f'<path d="{d(pts)}" stroke="{EMBER[n]}" stroke-width="{w:g}" {extra}/>'
def bead(pts, n, w, white=False):
    return f'<path class="b" d="{d(pts)}" stroke="{"#fff" if white else EMBER[n]}" stroke-width="{w:g}" style="animation-delay:-{n * 2.7 % 10:.1f}s"/>'
def drawing(pts, n, w, after=.2): return path(pts, n, w, f'opacity="{after}"') + path(pts, n, w, 'class="n" pathLength="1"')

def save(name, w, h, body, before='', after=''):
    open(f'{HERE}/{name}.svg', 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">{STYLE}<g id="still"/>{before}'
        f'<g fill="none" stroke-linecap="round" stroke-linejoin="round">{body}</g>{after}</svg>\n')

def big(word, x, y, size): return f'<path fill="#fff" transform="translate({x} {y}) scale({size / 100:g})" d="{WORDS[word]}"/>'

# ---- The first picture: the d of the icon, with the strands that aren't done yet stopping on the way.
def dee(s, x, y, leg, foot):
    """The d, its stem at x, and the leg it leaves on. The last point of the d itself is where it meets the leg."""
    q = lambda a, b: (x + (a - 640) * s, y + (b - 640) * s)
    return centre((x, -4), (x, q(0, 520)[1]), (q(646, 600), q(644, 640), q(632, 690)), (q(612, 790), q(520, 806), q(458, 792)), (q(356, 770), q(326, 676), q(342, 598)),
                  (q(360, 512), q(452, 470), q(532, 492)), (q(640, 522), (leg, q(0, 590)[1]), (leg, q(0, 740)[1])), (leg, foot))

def first(name, w, pane, h, S, at, word, items):
    s, x, y, leg = at; run = len(EMBER) - len(items); line = dee(s, x, y, leg, pane - 14); body = over = ''
    for n in range(7):
        o = (n - 3) * S['pitch'] * (1.12 if S is BIG else 1); pts = offset(line, o); t = S['w'] * 1.12
        if n < run:
            a, b = pts[-1][0], S['x'] + (n - 3) * S['pitch']; m = (pane + h) / 2
            pts = pts[:-1] + centre(pts[-1], ((a, m + 10), (b, m - 14), (b, h - 6)), (b, h + 4))
            body += path(pts, n, S['w']); over += bead(pts, n, S['w'] + .4, True)
        else:
            steps = items[6 - n]['steps']; done = sum(k == 'done' for k, _ in steps) / len(steps)
            stem, bowl = int(len(pts) * .13), int(len(pts) * .80)   # from where the stem ends to where the d closes
            at_ = min(len(pts) - 1, round(stem + (bowl - stem) * (.12 + .88 * done)))
            body += path(pts[at_:], n, S['w'], 'opacity=".28"') + path(pts[:at_ + 1], n, S['w'])
            if any(k == 'now' for k, _ in steps): body += path(pts[at_:at_ + 18], n, S['w'], 'class="n" pathLength="1"')
    save(name, w, h, body + f'<g clip-path="url(#p)">{over}</g>', f'<clipPath id="p"><rect width="{w}" height="{pane}"/></clipPath><rect width="{w}" height="{pane}" fill="{INK}"/>',
         ''.join(big(t, *p) for t, *p in word))

# ---- Beside each item: the strands that never stop, and the item's own strand crossing them to its steps.
def beside(name, item, n, run, S):
    steps = item['steps']; rail, end, w = S['rail'], S['gutter'] - 2, S['w']
    lines = math.ceil(len(item['about']) / S['line']) if item['about'] else 0
    h = FIRST + STEP * len(steps) + 24 * lines + 44; ys = [FIRST + i * STEP for i in range(len(steps))]; body = ''
    for m in range(run):
        pts = [(S['x'] + (m - 3) * S['pitch'], y) for y in (-4, h / 2, h + 4)]; body += path(pts, m, w) + bead(pts, m, w + 2.6)
    shipped = [y for y, (k, _) in zip(ys, steps) if k == 'done']
    stop = shipped[-1] + (8 if len(shipped) < len(steps) else 0) if shipped else 62
    come = ((rail * .72, 18), (rail, 8), (rail, 78 if shipped else 60))
    if len(shipped) < len(steps): tail = [(rail, stop)]
    else: r = min(end - rail, 24); tail = [(rail, stop - r), ((rail, stop - r * .45), (rail + r * .45, stop), (rail + r, stop)), (end, stop)]   # all of it shipped: it arrives
    body += path(centre((-4, 18), (rail * .18, 18), come, *tail), n, w)
    ahead = [(y, k) for y, (k, _) in zip(ys, steps) if k != 'done']
    for y, k in ahead:
        if k != 'now': continue
        r = min(end - rail, 24); body += drawing(centre((rail, stop), (rail, y - r), ((rail, y - r * .45), (rail + r * .45, y), (rail + r, y)), (end, y)), n, w)
    loose = [y for y, k in ahead if k == 'next']
    for y in loose:   # the strand is three threads, and they come apart
        near = y - 30; k = (end - rail) / 60
        for t, (dx, dy, bend) in enumerate([(-6, 15, 20), (0, 0, 12), (-13, -13, -2)]):
            o = (t - 1) * w / 3; reach, at = end + dx * k, y + dy * (.5 + k / 2)
            pts = centre((rail - o, stop - 3), (rail - o, near), ((rail - o, near + 16), (rail + 4 * k, at + bend * k * .3), (rail + 26 * k, at + bend * k * .35)),
                         ((rail + 40 * k, at + bend * k * .4), (reach - 12 * k, at - bend * k * .5), (reach, at - bend * k * .1)))
            body += path(pts, n, max(w / 3 + .1, 1.5))
    save(name, S['gutter'], h, body)

# ---- The last picture: the other strands never stop.
def always(name, w, h, S, run, word, deep, spread):
    body = over = ''
    for n in range(run):
        x = S['x'] + (n - 3) * S['pitch']; y = deep + (run - 1 - n) * spread; r = h * .42 + (n * 6)
        pts = centre((x, -4), (x, 20), ((x, y - r * .05), (x + r * .25, y), (x + r * 1.1, y)), (w * .7, y), (w + 12, y))
        body += path(pts, n, S['w']); over += bead(pts, n, S['w'] + .4, True)
    save(name, w, h + 20, body + over, f'<rect y="40" width="{w}" height="{h - 40}" fill="{INK}"/>', ''.join(big(t, *p) for t, *p in word))

# ---- ROADMAP.md
def picture(name, sizes, alt='', side='align="left"'):
    src = f'docs/images/roadmap/{name}'; out = '<picture>\n'
    for still in ('(prefers-reduced-motion: reduce)', ''):
        for width, end in sizes + ([(None, '')] if still else []):
            q = ' and '.join(x for x in (still, f'(max-width: {width}px)' if width else '') if x)
            out += f'  <source media="{q}" srcset="{src}{end}.svg{"#still" if still else ""}">\n'
    return out + f'  <img {side} src="{src}.svg" alt="{alt}">\n</picture>'
PANE, START, BESIDE = [(543, '-s'), (1279, '-m'), (1359, '-l')], [(543, '-s'), (1279, '-m')], [(1279, '-s')]
CLEAR = '<br clear="all">'

def read(text):
    body = re.search(r'<!-- next -->\n(.*?)<!-- /next -->', text, re.S)
    if not body: sys.exit('ROADMAP.md has lost its "<!-- next -->" or "<!-- /next -->" line.')
    items = []
    for part in re.split(r'^## ', re.sub(r'<picture>.*?</picture>|' + CLEAR, '', body[1], flags=re.S), flags=re.M)[1:]:
        title, *rest = [p.strip() for p in re.split(r'\n\s*\n', part) if p.strip()]
        about = rest.pop() if rest else ''   # always there: the paragraph after the steps
        kind = lambda t: 'now' if re.search(r'\]\([^)]*/pull/\d+\)', t) else 'next' if re.search(r'\]\([^)]*/issues\b[^)]*\)', t) else 'done'
        items.append(dict(title=title, steps=[(kind(t), t) for t in rest], about=about, slug=re.sub(r'\W+', '-', title.lower()).strip('-')))
    return items

def check(items):
    bad = 0
    for i in items:
        for kind, t in i['steps']:
            n = re.search(r'/(issues|pull)/(\d+)\)', t)
            if kind == 'done': continue
            if not n: print(f'  {i["title"]}: "{words(t)}" has no issue to vote on yet'); bad += 1; continue
            what = 'pr' if n[1] == 'pull' else 'issue'
            state = subprocess.run(['gh', what, 'view', n[2], '--repo', 'cristicretu/diri', '--json', 'state', '--jq', '.state'], capture_output=True, text=True)
            if state.returncode: sys.exit(state.stderr.strip())
            if state.stdout.strip() != 'OPEN': print(f'  {i["title"]}: "{words(t)}" is out of date, #{n[2]} is {state.stdout.strip().lower()}'); bad += 1
    return bad
def words(t): return re.sub(r'\s*\[(\w+)\]\([^)]*(?:pull|issues)[^)]*\)', '', t)
def shown(t): return re.sub(r'\[([^]]+)\]\([^)]*\)', r'\1', t)

def make():
    text = open(PAGE).read(); items = read(text); run = 7 - len(items)
    if not 1 <= len(items) <= 6: sys.exit('There are seven strands, and one has to run on: between one and six items.')
    for i in items:
        if not i['steps']: sys.exit(f'"{i["title"]}" needs at least one step and a last paragraph.')
        for _, t in i['steps']:
            if len(shown(t)) > LONGEST: print(f'  "{shown(t)}" is {len(shown(t))} characters. Over {LONGEST} it may take two lines on a phone.')
    for f in os.listdir(HERE):
        if f.endswith('.svg'): os.remove(f'{HERE}/{f}')
    N, F, A = 'Not', 'finished.', 'Always.'
    first('first', 1012, 440, 560, BIG, (.6, 246, 232, 292), [(N, 398, 190, 168), (F, 392, 350, 168)], items)
    first('first-l', 900, 420, 540, BIG, (.56, 226, 222, 270), [(N, 372, 178, 144), (F, 367, 314, 144)], items)
    first('first-m', 820, 400, 500, MID, (.54, 208, 212, 250), [(N, 338, 168, 132), (F, 333, 294, 132)], items)
    first('first-s', 324, 440, 530, SMALL, (.47, 236, 176, 297), [(N, 12, 352, 69), (F, 10, 414, 69)], items)
    for k, i in enumerate(items):
        beside(i['slug'], i, 6 - k, run, BIG); beside(i['slug'] + '-s', i, 6 - k, run, SMALL)
    beside_start(run)
    always('always', 1012, 400, BIG, run, [(A, 330, 220, 190)], 300, 20); always('always-l', 900, 380, BIG, run, [(A, 330, 200, 156)], 284, 20)
    always('always-m', 820, 360, MID, run, [(A, 230, 200, 160)], 270, 18); always('always-s', 324, 270, SMALL, run, [(A, 66, 128, 70)], 196, 11)
    out = ''
    for i in items:
        out += picture(i['slug'], BESIDE) + f'\n\n## {i["title"]}\n\n' + '\n\n'.join([t for _, t in i['steps']] + [i['about']] * bool(i['about'])) + f'\n\n{CLEAR}\n\n'
    text = re.sub(r'(<!-- next -->\n).*?(<!-- /next -->)', lambda m: m[1] + '\n' + out + m[2], text, flags=re.S)
    open(PAGE, 'w').write(text)
    print('\n'.join(f'{i["title"]}: ' + ', '.join(dict(done='shipped', now='being worked on', next='loose')[k] for k, _ in i['steps']) for i in items))
    return items

def beside_start(run):   # beside the title and the introduction
    for end, S, h in (('', BIG, 336), ('-m', SMALL, 348), ('-s', SMALL, 590)):
        body = ''
        for m in range(run):
            pts = [(S['x'] + (m - 3) * S['pitch'], y) for y in (-4, h / 2, h + 4)]; body += path(pts, m, S['w']) + bead(pts, m, S['w'] + 2.6)
        save('start' + end, S['gutter'], h, body)

def make_words(font):
    from fontTools.ttLib import TTFont
    from fontTools.varLib.instancer import instantiateVariableFont
    from fontTools.pens.svgPathPen import SVGPathPen
    from fontTools.pens.transformPen import TransformPen
    f = instantiateVariableFont(TTFont(font), dict(wght=690, opsz=32)); g, c, k = f.getGlyphSet(), f.getBestCmap(), 100 / f['head'].unitsPerEm; out = {}
    for w in ('Not', 'finished.', 'Always.'):
        pen = SVGPathPen(g, lambda v: f'{v:.1f}'.rstrip('0').rstrip('.')); x = 0
        for ch in w: g[c[ord(ch)]].draw(TransformPen(pen, (k, 0, 0, -k, x, 0))); x += g[c[ord(ch)]].width * k - 5.2
        out[w] = pen.getCommands()
    json.dump(out, open(f'{HERE}/words.json', 'w'), indent=0)

if __name__ == '__main__':
    if '--words' in sys.argv: make_words(sys.argv[sys.argv.index('--words') + 1])
    WORDS = json.load(open(f'{HERE}/words.json')); items = make()
    if '--check' in sys.argv and check(items): sys.exit(1)

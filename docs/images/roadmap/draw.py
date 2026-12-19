#!/usr/bin/env python3
"""Draws the lines in ROADMAP.md from its own words. Plain Python, nothing to install.

  python3 docs/images/roadmap/draw.py            after editing ROADMAP.md
  python3 docs/images/roadmap/draw.py --check    also asks GitHub (gh) which lines are out of date

Everything between "<!-- next -->" and "<!-- /next -->" is read from ROADMAP.md, and its pictures are
put back. An item is a heading, one line per step, then one last paragraph that says what it is for.
What a step links to says how far it is:
  Agents write notes back.                       shipped: the strand runs past it
  Agents steer agents. [Follow](…/pull/12)       being worked on: the strand is drawing itself
  Send to-dos to agents. [Vote](…/issues/9)      not started: the strand comes loose

There are seven strands. Each item takes the outermost one, and the rest run on beside what Diri always does.
GitHub puts steps 40 px apart if they fit on one line, so keep them short. On a phone the column is 294 to 477 px.
"""
import math, os, re, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, os.path.join(HERE, '..'))
from ribbon import EMBER, centre, d

PAGE = os.path.join(HERE, '../../../ROADMAP.md')
WIDE = dict(pitch=6, w=3.8, rail=54, gutter=86, line=62)    # line: characters of a sentence that fit
PHONE = dict(pitch=4.5, w=3, rail=39, gutter=54, line=25)
STEP, FIRST = 40, 90                                        # where GitHub puts the steps
LONGEST = 30                                                # characters of a step that fit on a phone
STYLE = ('<style>.n{stroke-dasharray:1;animation:n 5s cubic-bezier(.4,0,.2,1) infinite}@keyframes n{0%{stroke-dashoffset:1}70%,90%{stroke-dashoffset:0;opacity:1}100%{stroke-dashoffset:0;opacity:0}}'
         '#still:target~g .n{animation:none;stroke-dashoffset:.45}@media(prefers-reduced-motion:reduce){.n{animation:none;stroke-dashoffset:.45}}</style>')

def path(pts, n, w, extra=""): return f'<path d="{d(pts, 7)}" stroke="{EMBER[n]}" stroke-width="{w:g}" {extra}/>'
def x(n, S): return 3 + n * S['pitch']
def save(name, w, h, body, before=''):
    open(f'{HERE}/{name}.svg', 'w').write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">{STYLE}<g id="still"/>{before}'
        f'<g fill="none" stroke-linecap="round" stroke-linejoin="round">{body}</g></svg>\n')

def straight(name, S, h, run, top=-4, fade=False):
    body = ''.join(path([(x(m, S), y) for y in (top, h / 2, h + 4)], m, S['w']) for m in range(run))
    if fade: body = f'<g mask="url(#m)">{body}</g>'
    save(name, S['gutter'], h, body, f'<linearGradient id="g" x2="0" y2="1"><stop offset=".6" stop-color="#fff"/><stop offset="1" stop-color="#000"/></linearGradient><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="{S["gutter"]}" height="{h}"><rect width="{S["gutter"]}" height="{h}" fill="url(#g)"/></mask>' if fade else '')

def beside(name, item, n, S):
    """The strands that run on, and strand n leaving them for the item's steps."""
    steps = item['steps']; rail, end, w, a = S['rail'], S['gutter'] - 2, S['w'], x(n, S)
    h = FIRST + STEP * len(steps) + 24 * math.ceil(len(item['about']) / S['line']) + 44; ys = [FIRST + i * STEP for i in range(len(steps))]
    body = ''.join(path([(x(m, S), y) for y in (-4, h / 2, h + 4)], m, w) for m in range(n))
    shipped = [y for y, (k, _) in zip(ys, steps) if k == 'done']; r = min(end - rail, 22)
    def turn(y): return [(rail, y - r), ((rail, y - r * .45), (rail + r * .45, y), (rail + r, y)), (end, y)]
    stop = shipped[-1] + 6 if shipped else 66; leave = [(a, 2), ((a, 34), (rail, 30), (rail, 62))]
    body += path(centre((a, -4), *leave, *(turn(shipped[-1]) if len(shipped) == len(steps) else [(rail, stop)])), n, w)
    for y, (k, _) in zip(ys, steps):
        if k == 'now':
            pts = centre((rail, stop), *turn(y)); body += path(pts, n, w, 'opacity=".2"') + path(pts, n, w, 'class="n" pathLength="1"')
        if k == 'next':   # the strand is three threads, and they come apart
            near, k = y - 28, (end - rail) / 30
            for t, (dx, dy) in enumerate([(-5, 11), (0, 1), (-8, -9)]):
                o = (t - 1) * w / 3; reach, at = end + dx * k, y + dy * (.4 + k * .6)
                pts = centre((rail - o, stop - 3), (rail - o, near), ((rail - o, near + 16), (rail + 2 * k, at + 6 * k), (rail + 13 * k, at + 4 * k)), ((rail + 19 * k, at + 3 * k), (reach - 7 * k, at - 2 * k), (reach, at)))
                body += path(pts, n, max(w / 3, 1.3))
    save(name, S['gutter'], h, body)

# ---- ROADMAP.md
CLEAR = '<br clear="all">'
def picture(name):
    src = f'docs/images/roadmap/{name}'; still = '(prefers-reduced-motion: reduce)'; phone = '(max-width: 543px)'
    return (f'<picture>\n  <source media="{still} and {phone}" srcset="{src}-s.svg#still">\n  <source media="{still}" srcset="{src}.svg#still">\n'
            f'  <source media="{phone}" srcset="{src}-s.svg">\n  <img align="left" src="{src}.svg" alt="">\n</picture>')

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
    text = open(PAGE).read(); items = read(text)
    if not 1 <= len(items) <= 6: sys.exit('There are seven strands, and one has to run on: between one and six items.')
    for i in items:
        if not i['steps']: sys.exit(f'"{i["title"]}" needs at least one step and a last paragraph.')
        for _, t in i['steps']:
            if len(shown(t)) > LONGEST: print(f'  "{shown(t)}" is {len(shown(t))} characters. Over {LONGEST} it may take two lines on a phone.')
    for f in os.listdir(HERE):
        if f.endswith('.svg'): os.remove(f'{HERE}/{f}')
    out = ''
    for end, S, start, always in (('', WIDE, 296, 330), ('-s', PHONE, 520, 660)):
        straight('start' + end, S, start, 7, top=30); straight('always' + end, S, always, 7 - len(items), fade=True)
        for k, i in enumerate(items): beside(i['slug'] + end, i, 6 - k, S)
    for i in items:
        out += picture(i['slug']) + f'\n\n## {i["title"]}\n\n' + '\n\n'.join([t for _, t in i['steps']] + [i['about']]) + f'\n\n{CLEAR}\n\n'
    open(PAGE, 'w').write(re.sub(r'(<!-- next -->\n).*?(<!-- /next -->)', lambda m: m[1] + '\n' + out + m[2], text, flags=re.S))
    print('\n'.join(f'{i["title"]}: ' + ', '.join(dict(done='shipped', now='being worked on', next='loose')[k] for k, _ in i['steps']) for i in items))
    return items

if __name__ == '__main__':
    items = make()
    if '--check' in sys.argv and check(items): sys.exit(1)

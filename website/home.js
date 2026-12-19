// The home page is a working picture of the app: the parts behave as they do in Diri, with made-up chats.
// Nothing runs until someone does something, and the landscape (scene.js) moves only while an agent works.
const $ = (s, root = document) => root.querySelector(s), $$ = (s, root = document) => [...root.querySelectorAll(s)];
const still = matchMedia('(prefers-reduced-motion: reduce)'), EASE = 'cubic-bezier(.23, 1, .32, 1)';
const make = html => { const t = document.createElement('template'); t.innerHTML = html.trim(); return t.content.firstElementChild; };
const esc = s => s.replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c]);
const wait = ms => new Promise(done => setTimeout(done, ms));
const move = (el, frames, ms = 240) => still.matches ? null : el.animate(frames, { duration: ms, easing: EASE });
const slide = (el, from, to = el.getBoundingClientRect()) => move(el, [{ transform: `translate(${from.left - to.left}px, ${from.top - to.top}px)` }, { transform: 'none' }]);

const AGENTS = {
  claude: { name: 'Claude', models: [['Opus', '5.5'], ['Fable', '5.2'], ['Sonnet', '5.5'], ['Haiku', '5.5']] },
  codex: { name: 'Codex', models: [['Astra', '6.3'], ['Sol', '6.2'], ['Terra', '6.1']] },
  gemini: { name: 'Gemini', models: [['Neon', '4'], ['Carbon', '4'], ['Hydrogen', '4']] },
  cursor: { name: 'Cursor' }, copilot: { name: 'Copilot' }, opencode: { name: 'OpenCode' }, grok: { name: 'Grok' },
};
const LEVELS = ['Default', 'Low', 'Medium', 'High', 'Extra high', 'Max'];
const logo = agent => `<span class="agent-logo l-${agent}" aria-hidden="true"></span>`;
const NINE = `<span class="nine">${Array.from({ length: 9 }, (_, i) => `<i style="--i:${i % 3 + Math.floor(i / 3)}"></i>`).join('')}</span>`;

// What happens in each chat. A step is [while it runs, once it has run, what it is about, the page, milliseconds, result].
const CMD = (cmd, ...out) => [`<span class="mu">$</span> ${cmd}`, ...out];
const CHATS = {
  address: {
    title: 'Add address book to checkout', agent: 'claude', state: 'needs',
    talk: `<p class="said">Let people save more than one address and pick one at checkout.</p><div class="reply"><p class="who needs">${logo('claude')}<span>Waiting for you</span></p><div class="ans"><p class="k">The form and the picker are in place. Next I need the new table on staging, so I can try them with real rows.</p></div></div>`,
    card: { title: 'Run a command', cmd: 'pnpm db:migrate --env staging', options: [['once', 'Allow once'], ['always', 'Always allow pnpm db:migrate', '', 'mid'], ['deny', 'Deny']] },
    steps: how => how === 'deny' ? [['Reading', 'Read', 'docker-compose.yml', ['services:', '  <span class="fn">db</span>:', '    image: postgres:17'], 1500], ['Running', 'Ran', 'the checkout tests on a local copy', CMD('pnpm vitest run checkout', '', '<span class="ad">31 passed</span>'), 2200, '31 passed']]
      : [['Running', 'Ran', 'the migration', CMD('pnpm db:migrate --env staging', '', '0042_addresses.sql  <span class="ad">applied</span>'), 1900],
        ['Editing', 'Edited', 'Checkout.tsx', ['  <span class="kw">const</span> saved = <span class="fn">useAddresses</span>(customer)', '<span class="ad">+</span> <span class="kw">const</span> first = saved.<span class="fn">toSorted</span>(byLastUsed)[0]', '<span class="ad">+</span> <span class="kw">const</span> [address, pick] = <span class="fn">useState</span>(first)', '  <span class="kw">return</span> &lt;<span class="fn">AddressPicker</span> all={saved} value={address}'], 2500, '<span class="ad">+2</span>'],
        ['Running', 'Ran', 'the checkout tests', CMD('pnpm vitest run checkout', '', '<span class="ad">31 passed</span>'), 2100, '31 passed']],
    answer: how => how === 'deny' ? ['I left staging alone and tried it on a copy on this Mac instead. The picker works, and all 31 tests pass.', 'Run the migration yourself before you deploy: <code>pnpm db:migrate --env staging</code>']
      : ['People can now save several addresses and pick one at checkout.', 'The last one they used comes first. Deleting an address never changes a past order.', 'All 31 tests pass.'],
  },
  dark: {
    title: 'Dark mode for the reading view', agent: 'codex', state: 'needs',
    talk: `<p class="said">Add a dark mode to the reading view. Follow the system setting.</p><div class="reply"><p class="who needs">${logo('codex')}<span>Waiting for you</span></p><div class="ans"><p class="k">Text, links and code blocks follow the system now. Photos are the open question: bright ones glare against the dark page.</p></div></div>`,
    card: { title: 'Which photos should dim in dark mode?', options: [['all', 'All of them', 'Same brightness everywhere'], ['bright', 'Only bright ones', 'Measured when a photo is added'], ['none', 'None', 'Leave photos as they are']] },
    steps: how => [['Editing', 'Edited', how === 'bright' ? 'photo.ts' : 'reading.css', how === 'bright' ? ['<span class="kw">export function</span> <span class="fn">glares</span>(photo) {', '<span class="ad">+</span> <span class="kw">return</span> <span class="fn">mean</span>(photo.luma) &gt; <span class="fn">.72</span>', '}'] : ['<span class="kw">@media</span> (prefers-color-scheme: dark) {', how === 'none' ? '  .page img { <span class="fn">filter</span>: none }' : '<span class="ad">+</span> .page img { <span class="fn">filter</span>: brightness(.85) }', '}'], 2200, '<span class="ad">+1</span>'], ['Comparing', 'Compared', 'twelve pages in both themes', CMD('pnpm shots --themes light,dark', '', '<span class="ad">12 pages, no surprises</span>'), 2200]],
    answer: how => [{ all: 'Every photo now sits at 85% brightness in dark mode.', bright: 'Only photos that glare are dimmed. The rest look the same in both themes.', none: 'Photos stay exactly as they are in both themes.' }[how], 'I compared twelve pages in light and dark. Nothing else changed.'],
  },
  receipts: {
    title: 'Customers get two receipts', agent: 'claude', state: '',
    talk: `<p class="said">Some customers get the same receipt twice. Find out why.</p><div class="reply"><p class="who">${logo('claude')}<span>Worked for 3m 32s</span></p><div class="ans"><p class="k">It’s the retry, not the webhook. When the mail provider takes longer than ten seconds we give up and send again, but the first one has already gone out.</p><p class="k">There are three ways to stop it:</p><ul><li class="k">Give each receipt a key, so a second try is the same message</li><li class="k">Wait thirty seconds instead of ten</li><li class="k">Ask the provider whether it was sent before trying again</li></ul><p class="k">I would take the first:</p><pre class="k"><span class="kw">await</span> mail.<span class="fn">send</span>(receipt, {\n  idempotencyKey: <span class="st">\`receipt-\${order.id}\`</span>,\n})</pre></div></div>`,
  },
  cent: {
    title: 'Cart total is off by a cent', agent: 'claude', state: '',
    talk: `<p class="said">The cart and the invoice are a cent apart. Why?</p><div class="reply"><p class="who">${logo('claude')}<span>Worked for 1m 28s</span></p><div class="ans"><p class="k">The cart rounds tax once and the invoice rounds it on every line. I moved the rounding into <code>taxForLine</code>, so now they agree.</p></div></div><p class="said">Codex, review the change</p><div class="reply"><p class="who">${logo('codex')}<span>Worked for 1m 36s</span></p><div class="ans"><p class="k">The rounding is right, but the discount comes off afterwards. A 15% code can still bring the cent back.</p></div></div>`,
  },
  sync: {
    title: 'Sync stops after sleep', agent: 'gemini', state: 'new',
    talk: `<p class="said">Sync never starts again when the Mac wakes up.</p><div class="reply"><p class="who">${logo('gemini')}<span>Worked for 4m 9s</span></p><div class="ans"><p class="k">The queue waited for a timer that doesn’t run while the Mac sleeps. It now starts again as soon as the network is back.</p><p class="k">I put the Mac to sleep in the middle of an upload to check, and the upload finished.</p></div></div>`,
  },
};

CHATS.bundle = { title: 'Trim the bundle', agent: 'claude', state: '', talk: `<p class="said">Make the first load smaller.</p><div class="reply"><p class="who">${logo('claude')}<span>Worked for 2m 40s</span></p><div class="ans"><p class="k">The map was loaded on every page. Now it loads only on the two pages that show one.</p></div></div>` };
CHATS.feed = { title: 'RSS feed drops images', agent: 'gemini', state: '', talk: `<p class="said">Images are missing from the feed.</p><div class="reply"><p class="who">${logo('gemini')}<span>Worked for 1m 5s</span></p><div class="ans"><p class="k">The feed used paths that only work on the site itself. They are full addresses now.</p></div></div>` };

/* ── Lists you press, slide and let go on, or walk through with the keyboard ── */
// items: [{ el, take(event) }]. The pointer says nothing until it has really moved.
function list(root, items, { at = 0, start, close, key, hot = () => {} }) {
  let cur = at, moved = !start;
  const light = i => { cur = i; items.forEach((it, n) => it.el.classList.toggle('hot', n === i)); hot(items[i], i); };
  const under = e => { const el = document.elementFromPoint(e.clientX, e.clientY); return items.findIndex(it => it.el.contains(el)); };
  const onMove = e => { if (!moved && Math.hypot(e.clientX - start.x, e.clientY - start.y) < 7) return; moved = true; const i = under(e); if (i >= 0) { if (i !== cur) light(i); items[i].over?.(e); } };
  let pressed = !!start;
  const onUp = e => { const first = pressed; pressed = false; if (first && !moved) return; const i = under(e); if (i >= 0) items[i].take(e); else if (!first || moved) end(); };
  const onDown = e => { if (!root.contains(e.target)) { e.preventDefault(); end(); } };
  const onKey = e => {
    const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
    if (key?.(e, items[cur])) { e.preventDefault(); return; }
    if (step) light((cur + step + items.length) % items.length);
    else if (e.key === 'Enter' || e.key === ' ') items[cur].take(e);
    else if (e.key === 'Escape' || e.key === 'Tab') end(true);
    else if (/^[a-z]$/i.test(e.key) && !e.metaKey && !e.ctrlKey) { const i = items.findIndex(it => it.name?.toLowerCase().startsWith(e.key.toLowerCase())); if (i < 0) return; light(i); }
    else return;
    e.preventDefault(); e.stopPropagation();
  };
  const bound = [['pointermove', onMove], ['pointerup', onUp], ['pointerdown', onDown, true], ['keydown', onKey, true]];
  for (const [type, fn, capture] of bound) addEventListener(type, fn, capture);
  const scrolled = () => end(); addEventListener('resize', scrolled);
  function end(back) { stop(); close(back); }
  function stop() { for (const [type, fn, capture] of bound) removeEventListener(type, fn, capture); removeEventListener('resize', scrolled); }
  light(cur);
  return { stop, end, light };
}

/* ── A chat ── */
let busy = 0;
const setBusy = by => { busy += by; document.dispatchEvent(new CustomEvent('diri:work', { detail: busy > 0 })); };
class Chat {
  constructor(id, root, { onState = () => {}, onAgent = () => {} } = {}) {
    Object.assign(this, { id, data: CHATS[id], agent: CHATS[id].agent, model: 0, level: 3, state: CHATS[id].state, onState, onAgent, notes: new Map(), run: 0, queue: [], step: '', answer: null });
    this.root = root;
    if (!root.firstElementChild) this.render();
    this.talk = $('.talk', root); this.col = $('.col', this.talk); this.dock = $('.dock > .col', root); this.slot = $('.home-slot', root);
    this.box = $('.box', root); this.text = $('textarea', root); this.send = $('.send', root); this.foot = $('.foot', root);
    this.text.addEventListener('input', () => this.typed());
    this.text.addEventListener('keydown', e => this.keys(e));
    this.send.addEventListener('click', () => this.submit());
    root.addEventListener('click', e => this.click(e));
    root.addEventListener('pointerover', e => { const o = e.target.closest('.opt'); if (o) $$('.opt', root).forEach(x => x.classList.toggle('hot', x === o)); });
    root.addEventListener('focusin', e => { if (e.target.matches('.opt')) $$('.opt', root).forEach(x => x.classList.toggle('hot', x === e.target)); });
    root.addEventListener('pointerdown', e => { const p = e.target.closest('.pick'); if (p && !e.button) { e.preventDefault(); this.pick(e); } });
    this.typed(); this.ready();
  }
  render() {
    const d = this.data;
    this.root.innerHTML = `<div class="c-head"><button type="button" class="menu" aria-label="Chats"><span class="icon i-side"></span></button>${logo(this.agent)}<b>${d.title}</b><span class="doing"></span></div><div class="talk"><div class="col">${d.talk}</div></div><div class="dock"><div class="col">${d.card ? this.card() : ''}<div class="home-slot"><div class="box"><textarea rows="1" aria-label="Message" placeholder="Message…"></textarea><button type="button" class="send" aria-label="Send" disabled></button></div></div><div class="foot">${this.label()}</div></div></div>`;
  }
  card() {
    const c = this.data.card;
    return `<div class="card" role="group" aria-label="${c.title}"><p>${c.title}</p>${c.cmd ? `<div class="cmd"><span class="mu">$</span> ${c.cmd}</div>` : ''}${c.options.map(([id, name, more, cls = ''], i) => `<button type="button" class="opt ${cls}${i ? '' : ' hot'}" data-how="${id}"><span>${name}</span>${more ? `<small>${more}</small>` : ''}</button>`).join('')}</div>`;
  }
  label() { const m = AGENTS[this.agent].models?.[this.model]; return `<button type="button" class="pick" aria-haspopup="listbox" aria-label="Model: ${m ? m.join(' ') : AGENTS[this.agent].name}">${logo(this.agent)}${m ? `${m[0]} <i>${m[1]}</i>` : AGENTS[this.agent].name}</button><span class="perm">Auto</span><span class="icon i-plus" aria-hidden="true"></span>`; }
  set(state, step = '') { this.state = state; this.step = step; this.root.classList.toggle('working', state === 'work'); $('.doing', this.root).innerHTML = state === 'work' ? step : ''; this.ready(); this.onState(this); }
  ready() { this.root.classList.toggle('ready', this.state !== 'work' && this.state !== 'needs'); }
  end() { this.talk.scrollTop = this.talk.scrollHeight; }
  placeholder() { this.text.placeholder = this.state === 'work' ? 'Follow up…' : this.state === 'needs' && this.data.card?.cmd ? 'Reply to deny with a note' : 'Message…'; }
  typed() { this.send.disabled = !this.text.value.trim() && !this.notes.size; }

  click(e) {
    const opt = e.target.closest('.opt'), who = e.target.closest('.who[aria-expanded]'), line = e.target.closest('.k'), note = e.target.closest('.note');
    if (opt) return this.allow(opt.dataset.how);
    if (who) return this.unfold(who);
    if (e.target.closest('.box, a, .pick, .foot')) return;
    if (note) return this.go(note.line);
    if (line && this.root.classList.contains('ready') && !getSelection().toString()) return this.go(line);
    if (this.at && e.target.closest('.talk')) this.go(null);
  }
  // Answering here or on the phone is the same answer.
  allow(how) {
    if (this.state !== 'needs') return;
    const card = $('.card', this.root), from = $('.cmd', card)?.getBoundingClientRect(), had = this.root.contains(document.activeElement);
    const who = $('.who.needs', this.root); who.classList.remove('needs');
    card.remove();
    if (had) this.text.focus({ preventScroll: true });
    this.work($('.reply:last-child', this.col), this.data.steps(how), this.data.answer(how), from);
  }
  async work(reply, steps, answer, from) {
    const run = ++this.run, gone = () => run !== this.run, t0 = performance.now();
    const label = $('.who span:last-child', reply), secs = () => Math.max(1, Math.round((performance.now() - t0) / 1000));
    const tell = () => { label.textContent = `Working for ${secs()}s`; };
    tell(); const clock = setInterval(() => gone() || document.hidden || tell(), 1000);
    setBusy(1); this.stop = () => { clearInterval(clock); setBusy(-1); this.stop = null; };
    this.set('work', 'Thinking'); this.placeholder(); this.answer = null;
    const pages = make('<div class="pages"></div>'); reply.append(pages);
    const all = this.pages(pages);
    this.end();
    for (const [doing, , about, lines, ms] of steps) {
      const typed = doing === 'Editing', page = make(`<button type="button" class="page"><pre>${lines.map(l => `<span class="ln wait">${l || ' '}</span>`).join('')}</pre><span class="cap">${doing} <b>${about}</b></span></button>`);
      all.push(page);
      this.set('work', `${doing} ${about}`); this.end();
      const ln = $$('.ln', page); ln[0].classList.remove('wait');
      if (from) { slide($('pre', page), { left: from.left + 12, top: from.top + 6 }); from = null; }
      for (const l of ln.slice(1)) { await wait(typed ? ms / (ln.length + 1) : ms * .6 / ln.length + 120); if (gone()) return; l.classList.remove('wait'); }
      await wait(typed ? 700 : ms * .4); if (gone()) return;
      const step = steps.find(s => s[2] === about && s[0] === doing);
      $('.cap', page).innerHTML = `${step[1]} <b>${about}</b>${step[5] ? `<em>${step[5]}</em>` : ''}`;
    }
    let n = 0;
    const words = html => html.split(/(<[^>]+>[^<]*<\/[^>]+>|\s+)/).map(w => w && w.trim() ? `<span class="word" style="--i:${n++}">${w}</span>` : w).join('');
    const last = make(`<div class="page last"><div class="ans">${answer.map(p => `<p class="k">${words(p)}</p>`).join('')}</div></div>`);
    all.push(last, true); this.set('work', 'Writing'); this.end(); this.answer = answer;
    await wait(still.matches ? 0 : n * 26 + 500); if (gone()) return;
    // The cards go, the words stay exactly where they were.
    this.col.style.minHeight = `${this.talk.scrollTop + this.talk.clientHeight}px`; pages.classList.add('over'); pages.style.height = `${last.offsetHeight}px`; $$('.word', last).forEach(w => w.replaceWith(...w.childNodes));
    const kept = steps;
    await wait(still.matches ? 0 : 260); if (gone()) return;
    $$('.page:not(.last)', pages).forEach(p => p.remove()); pages.style.height = 'auto'; last.style.position = 'static';
    if (kept.length) { const who = $('.who', reply), b = make(`<button type="button" class="who" aria-expanded="false">${logo(this.agent)}<span>Worked for ${secs()}s</span><span class="icon i-right" aria-hidden="true"></span></button>`); b.steps = kept; who.replaceWith(b); }
    else label.textContent = `Worked for ${secs()}s`;
    this.stop(); this.set(this.seen?.() === false ? 'new' : 'done'); this.placeholder();
    if (this.queue.length) { const next = this.queue; this.queue = []; next.forEach(q => q.classList.remove('later')); await wait(500); if (!gone()) this.respond(next.length); }
  }
  // Pages stand behind the newest one. Resting on their edges slides them apart, a click brings one forward.
  pages(el) {
    const order = []; let front = null, timer = 0, last = 0;
    const lay = () => {
      const rest = order.filter(p => p !== front).reverse(), now = [front, ...rest], open = el.classList.contains('spread');
      now.forEach((p, d) => { p.style.setProperty('--d', d); p.dataset.d = Math.min(d, 4); });
      el.style.height = `${Math.max(126, front.offsetHeight) + (open ? (now.length - 1) * 28 : Math.min(3, now.length - 1) * 14) + (now.length > 1 && !open ? 10 : 0)}px`;
      if (front.classList.contains('last')) rest.forEach(p => { p.style.height = `${Math.max(126, front.offsetHeight)}px`; });
    };
    const spread = on => { clearTimeout(timer); if (el.classList.toggle('spread', on && order.length > 1 && !el.classList.contains('over'))) this.end(); if (front) lay(); };
    el.addEventListener('pointermove', e => { const slow = Math.abs(e.movementX) + Math.abs(e.movementY) < 6, low = e.clientY > front.getBoundingClientRect().bottom - 4; if (low && slow && e.pointerType !== 'touch') { clearTimeout(timer); timer = setTimeout(spread, 90, true); } last = e.timeStamp; });
    el.addEventListener('pointerleave', () => spread(false));
    el.addEventListener('click', e => { const p = e.target.closest('.page:not(.last)'); if (!p || el.classList.contains('over')) return; e.stopPropagation(); this.pinned = p !== order.at(-1); front = p; if (e.pointerType === 'touch') spread(false); lay(); });
    return { push: (page, force) => { if (force) { this.pinned = false; spread(false); } order.push(page); el.append(page); if (!this.pinned) front = page; page.classList.add('in'); lay(); } };
  }
  unfold(who) {
    const open = who.getAttribute('aria-expanded') === 'true'; who.setAttribute('aria-expanded', !open);
    if (open) { who.nextElementSibling.remove(); return; }
    const old = make(`<div class="old">${who.steps.map(([, done, about, , , res]) => `<button type="button">${done} <b>${about}</b>${res ? `<em>${res}</em>` : ''}</button>`).join('')}</div>`);
    $$('button', old).forEach((b, i) => b.addEventListener('click', () => { if (b.nextElementSibling?.matches('pre')) b.nextElementSibling.remove(); else b.after(make(`<pre>${who.steps[i][3].map(l => `<span class="ln" style="display:block">${l || ' '}</span>`).join('')}</pre>`)); }));
    who.after(old); move(old, [{ opacity: 0, transform: 'translateY(-6px)' }, { opacity: 1, transform: 'none' }], 200);
  }

  /* The message box goes to the line you answer, and what you wrote stays there. */
  go(line, focus = true) {
    if (line === this.at) { if (focus) this.text.focus({ preventScroll: true }); return; }
    const from = this.box.getBoundingClientRect(), y = line?.getBoundingClientRect().top;
    const place = (where, el) => where ? (where.matches('li') ? where.append(el) : where.after(el)) : this.slot.append(el);
    const words = this.text.value;
    if (words.trim()) { const note = make('<div class="note"></div>'); note.textContent = words; note.line = this.at; place(this.at, note); this.notes.set(this.at, note); }
    const back = this.notes.get(line); if (back) { this.text.value = back.textContent; back.remove(); this.notes.delete(line); } else this.text.value = '';
    this.at?.classList.remove('lit'); line?.classList.add('lit'); this.at = line;
    place(line, this.box); this.root.classList.toggle('off', !!line);
    if (line) { this.talk.scrollTop += line.getBoundingClientRect().top - y; const over = this.box.getBoundingClientRect().bottom - this.talk.getBoundingClientRect().bottom + 20; if (over > 0) this.talk.scrollTop += over; this.text.placeholder = 'About this'; } else this.placeholder();
    slide(this.box, from); this.typed();
    if (focus) this.text.focus({ preventScroll: true });
  }
  keys(e) {
    if (e.isComposing) return;
    if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); this.submit(); }
    else if (e.key === 'Escape' && this.at) { e.preventDefault(); this.go(null); }
    else if ((e.key === 'ArrowUp' || e.key === 'ArrowDown') && !this.text.value && this.root.classList.contains('ready')) {
      const lines = [...$$('.k', this.col), null], i = this.at ? lines.indexOf(this.at) : lines.length - 1, next = lines[i + (e.key === 'ArrowUp' ? -1 : 1)];
      if (next !== undefined) { e.preventDefault(); this.go(next); }
    }
  }
  submit() {
    const here = this.text.value.trim(); if (!here && !this.notes.size) return;
    const quote = line => [...line.childNodes].filter(n => !n.matches?.('.box, .note')).map(n => n.textContent).join('').trim().split('\n')[0];
    const parts = [...$$('.k', this.col), null].flatMap(line => { const text = line === this.at ? here : this.notes.get(line)?.textContent.trim(); return text ? [(line ? `<q>${esc(quote(line))}</q>` : '') + `<span>${esc(text)}</span>`] : []; });
    const from = this.box.getBoundingClientRect(), quotes = parts.filter(p => p.startsWith('<q>')).length;
    for (const note of this.notes.values()) note.remove(); this.notes.clear(); this.text.value = '';
    if (this.state === 'needs') { this.allow('deny'); }
    const said = make(`<p class="said">${parts.join('')}</p>`); this.col.append(said);
    this.go(null); this.typed(); this.end(); slide(said, { left: said.getBoundingClientRect().left, top: from.top });
    if (this.state === 'work') { said.classList.add('later'); this.queue.push(said); return; }
    this.respond(quotes);
  }
  respond(quotes) {
    const name = AGENTS[this.agent].name, reply = make(`<div class="reply"><p class="who">${logo(this.agent)}<span></span></p></div>`); this.col.append(reply);
    this.work(reply, [], [`This copy of ${name} lives on a web page, so this is as far as it goes.`, `In Diri, the real one gets your message${quotes > 1 ? ', with each answer under the line it’s about' : quotes ? ', under the line it’s about' : ' and starts on it'}.`]);
  }

  /* The model’s name is the picker. */
  pick(e) {
    if (this.mods) return;
    const wrap = make('<div class="mods" role="listbox" aria-label="Model" tabindex="-1"></div>'), root = this.root; let prov = AGENTS[this.agent].models ? this.agent : 'claude', menu, k = this.level;
    const done = () => { menu?.stop(); wrap.remove(); root.classList.remove('picking'); this.mods = null; };
    const take = i => { done(); const swap = prov !== this.agent; this.agent = prov; this.model = i; this.level = k; this.relabel(); if (swap) this.onAgent(this); $('.pick', root).focus({ preventScroll: true }); };
    const fill = start => {
      menu?.stop();
      const models = AGENTS[prov].models, cur = prov === this.agent ? this.model : 0, order = [cur, ...models.keys()].filter((m, i, a) => a.indexOf(m) === i);
      const others = Object.keys(AGENTS).filter(a => AGENTS[a].models && a !== prov);
      wrap.innerHTML = order.map((m, i) => `<div class="nm" role="option" style="--i:${i}">${models[m][0]} <i>${models[m][1]}</i><span class="lv"><span class="track"><u></u>${LEVELS.map(() => '<s></s>').join('')}</span><em></em></span></div>`).join('') + `<div class="provs"><button type="button" class="on" tabindex="-1" aria-hidden="true">${logo(prov)}</button>${others.map((a, i) => `<button type="button" style="--i:${others.length - 1 - i}" data-p="${a}" aria-label="${AGENTS[a].name}">${logo(a)}</button>`).join('')}</div>`;
      const level = (el, n) => { el.style.setProperty('--k', n); $('em', el).textContent = LEVELS[n]; };
      const at = ev => { const s = ev.target.closest?.('.track') && $$('s', ev.target.closest('.track')); if (!s) return null; const i = s.findIndex(x => ev.clientX < x.getBoundingClientRect().right); return i < 0 ? s.length - 1 : i; };
      const names = order.map((m, i) => { const el = $$('.nm', wrap)[i]; return { el, name: models[m][0], over: ev => { const n = at({ target: document.elementFromPoint(ev.clientX, ev.clientY), clientX: ev.clientX }); level(el, n ?? k); el.k = n; }, take: () => { if (el.k != null) k = el.k; take(m); } }; });
      const provs = $$('[data-p]', wrap).map(el => ({ el, take: () => { prov = el.dataset.p; fill(); } }));
      menu = list(wrap, [...names, ...provs], { start, close: back => { done(); if (back) $('.pick', root).focus({ preventScroll: true }); }, hot: it => it.el.matches('.nm') && level(it.el, k), key: (ev, it) => {
        if (ev.key === 'ArrowLeft' || ev.key === 'ArrowRight') { k = Math.max(0, Math.min(5, k + (ev.key === 'ArrowRight' ? 1 : -1))); if (it.el.matches('.nm')) level(it.el, k); return true; }
        if (ev.key === 'ArrowUp' || ev.key === 'ArrowDown') { const i = names.indexOf(it), n = Math.max(0, Math.min(names.length - 1, i + (ev.key === 'ArrowUp' ? 1 : -1))); menu.light(n); return true; }
        if (ev.key === 'Tab') { const ids = Object.keys(AGENTS).filter(a => AGENTS[a].models); prov = ids[(ids.indexOf(prov) + (ev.shiftKey ? 2 : 1)) % 3]; fill(); return true; }
      } });
    };
    this.mods = wrap; this.foot.append(wrap); root.classList.add('picking'); fill({ x: e.clientX, y: e.clientY }); wrap.focus({ preventScroll: true });
  }
  relabel() {
    this.foot.innerHTML = this.label();
    const mine = $$('.reply:last-child .who .agent-logo, .c-head .agent-logo', this.root); mine.forEach(l => { l.className = `agent-logo l-${this.agent}`; });
  }
  // Another agent gets the same question from the start.
  restart(agent, model = 0) {
    this.run++; this.stop?.(); this.agent = agent; this.model = model; this.state = this.data.state; this.queue = []; this.notes.clear(); this.at = null; this.root.classList.remove('off');
    this.slot.append(this.box); this.text.value = ''; this.col.innerHTML = this.data.talk; $('.card', this.root)?.remove(); if (this.data.card) this.dock.prepend(make(this.card()));
    this.relabel(); this.set(this.state); this.placeholder(); this.typed(); this.end();
  }
}

/* ── The window at the top, its sidebar and the headline ── */
const win = $('[data-win]'), main = $('.main', win), chats = new Map(), h1 = $('#page-title'), nameEl = $('.who-name', h1), nowEl = $('.now', h1), says = $('[data-says]');
const rows = id => $(`.s-row[data-chat="${id}"]`, win);
const SAYS = { needs: 'needs you', work: 'is on it', done: 'is done', new: 'is done', '': 'is done' };
let open = 'address', phoneDraw = () => {};
const headline = chat => {
  const name = AGENTS[chat.agent].name, now = SAYS[chat.state];
  if (nameEl.textContent !== name) nameEl.textContent = name;
  if (nowEl.textContent !== now) { nowEl.textContent = now; move(nowEl, [{ opacity: 0, transform: 'translateY(.12em)' }, { opacity: 1, transform: 'none' }], 260); says.textContent = `${name} ${now}`; }
};
const mark = (row, chat) => { row.dataset.s = chat.state; row.classList.toggle('run', chat.state === 'work'); $('.mk', row).innerHTML = chat.state === 'work' ? NINE : ''; $('.agent-logo', row).className = `agent-logo l-${chat.agent}`; };
const chatOf = id => {
  if (!chats.has(id)) {
    let el = $(`.chat[data-chat="${id}"]`, main); if (!el) { el = make(`<div class="chat" data-chat="${id}" hidden></div>`); main.append(el); }
    const sync = chat => { mark(rows(id), chat); if (open === id) headline(chat); if (id === 'address') phoneDraw(chat); };
    const chat = new Chat(id, el, { onState: sync, onAgent: sync }); chat.seen = () => open === id; chats.set(id, chat); chat.placeholder();
  }
  return chats.get(id);
};
const show = id => {
  const from = chats.get(open), chat = chatOf(id); if (from && from !== chat) from.root.hidden = true;
  open = id; chat.root.hidden = false; if (chat.state === 'new') chat.set('done'); chat.end();
  $$('.s-row[data-chat]', win).forEach(r => r.setAttribute('aria-current', r.dataset.chat === id)); headline(chat); win.classList.remove('shown');
};
const closedLine = $('.closed', win), shut = $('[data-shut]', win), count = () => { $('b', closedLine).textContent = shut.children.length; };
closedLine.addEventListener('click', () => { const on = closedLine.getAttribute('aria-expanded') !== 'true'; closedLine.setAttribute('aria-expanded', on); shut.hidden = !on; if (on) { move(shut, [{ transform: 'translateY(34px)', opacity: 0 }, { transform: 'none', opacity: 1 }], 216); $('.list', win).scrollTop = 1e5; } });
win.addEventListener('click', e => {
  const away = e.target.closest('.away-btn'), row = e.target.closest('.s-row[data-chat]');
  if (e.target.closest('.menu')) return win.classList.toggle('shown');
  if (away) { row.home = row.nextElementSibling; row.up = row.parentElement; shut.prepend(row); $('.away-btn', row).remove(); count(); if (open === row.dataset.chat) { const next = $('.list > .s-row[data-chat]', win); if (next) show(next.dataset.chat); } return; }
  if (row) { if (shut.contains(row)) { const up = row.up ?? shut.parentElement; up.insertBefore(row, row.home?.parentElement === up ? row.home : up === shut.parentElement && !row.home ? shut : null); row.append(make('<span class="away-btn">Close</span>')); count(); } show(row.dataset.chat); }
  else if (win.classList.contains('shown') && !e.target.closest('.side')) win.classList.remove('shown');
});

// Press the name in the headline: the other agents fall out of it, and the one you take goes where it stood.
const outdoors = $('.outdoors'), others = $('.names', h1);
const unfoldNames = start => {
  const chat = chatOf(open), ids = Object.keys(AGENTS).filter(a => a !== chat.agent);
  others.innerHTML = ids.map((a, i) => `<div class="nm" role="option" style="--i:${i}"><span>${AGENTS[a].name}</span>${AGENTS[a].models ? `<span class="ms">${AGENTS[a].models.map(m => `<span>${m.join(' ')}</span>`).join('')}</span>` : ''}</div>`).join('');
  outdoors.classList.add('naming'); nameEl.setAttribute('aria-expanded', true);
  const done = () => { menu.stop(); outdoors.classList.remove('naming'); nameEl.setAttribute('aria-expanded', false); others.innerHTML = ''; };
  const take = (i, m = 0, e) => {
    const row = $$('.nm > span:first-child', others)[i].getBoundingClientRect(); done();
    if (chat.data.card) chat.restart(ids[i], m); else { chat.agent = ids[i]; chat.model = m; chat.relabel(); mark(rows(open), chat); headline(chat); }
    const to = nameEl.getBoundingClientRect(); nameEl.style.transformOrigin = '0 0'; move(nameEl, [{ transform: `translate(${row.left - to.left}px, ${row.top - to.top}px) scale(${row.height / to.height})` }, { transform: 'none' }], 280);
    if (e?.type === 'keydown') nameEl.focus({ preventScroll: true });
  };
  const items = $$('.nm', others).map((el, i) => { const ms = $$('.ms span', el); let m = -1; const lit = n => { m = n; ms.forEach((s, j) => s.classList.toggle('hot', j === n)); }; return { el, name: AGENTS[ids[i]].name, lit, over: e => lit(ms.indexOf(document.elementFromPoint(e.clientX, e.clientY))), step: by => lit(Math.max(-1, Math.min(ms.length - 1, m + by))), take: e => take(i, Math.max(0, m), e) }; });
  const menu = list(h1, items, { at: start ? -1 : 0, start, close: back => { done(); if (back) nameEl.focus({ preventScroll: true }); }, key: (e, it) => { if (!it && /^Arrow/.test(e.key)) { menu.light(0); return true; } if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') { it.step(e.key === 'ArrowRight' ? 1 : -1); return true; } } });
};
nameEl.addEventListener('pointerdown', e => { if (e.button) return; if (outdoors.classList.contains('naming')) return; e.preventDefault(); if (nameEl.hasPointerCapture?.(e.pointerId)) nameEl.releasePointerCapture(e.pointerId); unfoldNames({ x: e.clientX, y: e.clientY }); });
nameEl.addEventListener('keydown', e => { if (['Enter', ' ', 'ArrowDown'].includes(e.key) && !outdoors.classList.contains('naming')) { e.preventDefault(); e.stopPropagation(); unfoldNames(); } });
const address = chatOf('address'); address.end();

/* ── Answer the line ── */
{ const el = $('[data-lines]'); const chat = new Chat('receipts', el); chat.placeholder(); }

/* ── Panes held by their name ── */
{
  const board = $('[data-board]'), hole = $('.hole', board), panes = Object.fromEntries($$('.pn', board).map(p => [p.dataset.pn, p])), GAP = 1;
  let cols = [['chat'], ['term', 'diff']], held = null, big = null;
  const narrow = () => board.clientWidth < 640;
  const shape = c => narrow() ? [c.flat()] : c;
  const rects = (c, gap, inset) => { const W = board.clientWidth - inset * 2, H = board.clientHeight - inset * 2, s = shape(c), out = {}, w = (W - gap * (s.length - 1)) / s.length; s.forEach((col, i) => { const h = (H - gap * (col.length - 1)) / col.length; col.forEach((id, j) => { out[id] = { x: inset + i * (w + gap), y: inset + j * (h + gap), w, h }; }); }); return out; };
  const put = (el, r) => Object.assign(el.style, { left: `${r.x}px`, top: `${r.y}px`, width: `${r.w}px`, height: `${r.h}px` });
  const lay = (c = cols) => {
    const r = held ? rects(c, 8, 10) : big ? { [big]: { x: 0, y: 0, w: board.clientWidth, h: board.clientHeight } } : rects(c, GAP, 0);
    for (const [id, el] of Object.entries(panes)) { el.hidden = !!big && big !== id; if (id === held?.id) put(hole, r[id]); else if (r[id]) put(el, r[id]); }
  };
  const without = id => cols.map(c => c.filter(x => x !== id)).filter(c => c.length);
  // Where it would go is judged on the panes that stay, so what you see never argues with the pointer.
  const target = (id, x, y) => {
    const rest = without(id), r = rects(rest, 8, 10), W = board.clientWidth; let best = null;
    if (!narrow() && x > 0 && x < W && y > 0 && y < board.clientHeight) { if (x < W * .08) return [[id], ...rest]; if (x > W * .92) return [...rest, [id]]; }
    for (const [other, b] of Object.entries(r)) if (x >= b.x - 8 && x <= b.x + b.w + 8 && y >= b.y - 8 && y <= b.y + b.h + 8) best = [other, b];
    if (!best) return null;
    const [other, b] = best, fx = (x - b.x) / b.w, fy = (y - b.y) / b.h, i = rest.findIndex(c => c.includes(other)), c = rest.map(v => [...v]);
    const side = narrow() ? (fy < .5 ? 'top' : 'bottom') : [['left', fx], ['right', 1 - fx], ['top', fy], ['bottom', 1 - fy]].sort((a, q) => a[1] - q[1])[0][0];
    if (side === 'left') c.splice(i, 0, [id]); else if (side === 'right') c.splice(i + 1, 0, [id]);
    else c[i].splice(c[i].indexOf(other) + (side === 'bottom' ? 1 : 0), 0, id);
    return c;
  };
  for (const [id, el] of Object.entries(panes)) {
    const name = $('.pn-name', el);
    name.addEventListener('dblclick', () => { big = big ? null : id; lay(); });
    name.addEventListener('pointerdown', e => {
      if (e.button || big) return; const sx = e.clientX, sy = e.clientY, box = el.getBoundingClientRect(); let next = cols, frame = 0; const before = cols;
      name.setPointerCapture(e.pointerId);
      const mv = ev => {
        if (!held) { if (Math.hypot(ev.clientX - sx, ev.clientY - sy) < 4) return; held = { id }; board.classList.add('held'); el.classList.add('up'); el.style.transformOrigin = `${sx - box.left}px ${sy - box.top}px`; }
        cancelAnimationFrame(frame); frame = requestAnimationFrame(() => { if (!held) return; el.style.transform = `translate(${ev.clientX - sx}px, ${ev.clientY - sy}px) scale(${narrow() ? .7 : .5})`; const b = board.getBoundingClientRect(), t = target(id, ev.clientX - b.left, ev.clientY - b.top); if (t) next = t; lay(next); });
      };
      const up = (ev, cancel) => {
        name.removeEventListener('pointermove', mv); name.removeEventListener('pointerup', drop); name.removeEventListener('pointercancel', stop); removeEventListener('keydown', esc_, true); cancelAnimationFrame(frame);
        if (!held) return; cols = cancel ? before : next; held = null;
        const from = el.getBoundingClientRect(); board.classList.remove('held'); el.classList.remove('up'); el.style.transform = ''; el.style.transition = 'none'; lay(); const to = el.getBoundingClientRect(); requestAnimationFrame(() => { el.style.transition = ''; });
        el.classList.add('land'); const a = move(el, [{ transformOrigin: '0 0', transform: `translate(${from.left - to.left}px, ${from.top - to.top}px) scale(${from.width / to.width}, ${from.height / to.height})` }, { transformOrigin: '0 0', transform: 'none' }], 240); if (a) a.onfinish = () => el.classList.remove('land'); else el.classList.remove('land');
      };
      const drop = ev => up(ev), stop = ev => up(ev, true), esc_ = ev => { if (ev.key === 'Escape') { ev.preventDefault(); up(ev, true); } };
      name.addEventListener('pointermove', mv); name.addEventListener('pointerup', drop); name.addEventListener('pointercancel', stop); addEventListener('keydown', esc_, true);
    });
    name.addEventListener('keydown', e => {
      if (e.key === 'Enter') { big = big ? null : id; lay(); return; }
      const by = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[e.key]; if (!by || big) return; e.preventDefault();
      const i = cols.findIndex(c => c.includes(id)), j = cols[i].indexOf(id), c = cols.map(v => [...v]);
      if (by[1]) { const t = j + by[1]; if (t < 0 || t >= c[i].length) return; [c[i][j], c[i][t]] = [c[i][t], c[i][j]]; }
      else { c[i].splice(j, 1); if (cols[i].length > 1) c.splice(i + (by[0] > 0 ? 1 : 0), 0, [id]); else { const t = i + by[0]; if (!c[t]) return; c[t].push(id); c.splice(i, 1); } }
      cols = c; lay();
    });
  }
  lay(); requestAnimationFrame(() => board.classList.add('ready-m')); new ResizeObserver(() => { if (!held) { board.classList.remove('ready-m'); lay(); requestAnimationFrame(() => board.classList.add('ready-m')); } }).observe(board);
}

/* ── Who a chat is waiting for ── */
{
  const root = $('[data-family]'), chat = $('.chat', root), line = $('.wait-line', root), fam = $('.fam', root), side = $('.kids', root), parent = $('.s-row[data-kid=""]', root);
  const kids = [...$$('.s-row[data-kid]', side)].map(row => ({ row, id: row.dataset.kid, name: $('.t', row).textContent, agent: row.dataset.agent, doing: row.dataset.doing, task: row.dataset.task, done: row.dataset.done }));
  let menu = null, child = null;
  const waiting = () => kids.filter(k => !k.over).length;
  const count = () => { $('b', line).textContent = `${waiting()} sessions`; };
  const fold = back => { menu?.stop(); menu = null; chat.classList.remove('unfolded'); line.setAttribute('aria-expanded', false); if (back) line.focus({ preventScroll: true }); };
  const openKid = (kid, from) => {
    fold(); child?.remove();
    child = make(`<div class="chat child"><div class="c-head"><button type="button" class="back"><span class="icon i-left" aria-hidden="true"></span>Move the app to the new API</button>${logo(kid.agent)}<b>${kid.name}</b></div><div class="talk"><div class="col"><p class="said">${kid.task}</p><div class="reply"><p class="who">${logo(kid.agent)}<span>${kid.over ? 'Worked for 5m 12s' : kid.ask ? 'Waiting for you' : kid.doing}</span></p><div class="ans"><p>${kid.done}</p></div></div></div></div></div>`);
    if (kid.ask) $('.who', child).classList.add('needs');
    $('.main', root).append(child); const b = child.getBoundingClientRect();
    if (from) move(child, [{ transform: `translate(${from.left - b.left - 20}px, ${from.top - b.top}px) scale(.4, .1)`, opacity: 0 }, { opacity: 1, offset: .5 }, { transform: 'none' }], 260);
    $$('.s-row', root).forEach(r => r.setAttribute('aria-current', r === kid.row));
    const b2 = $('.back', child); b2.addEventListener('click', home); if (from) b2.focus({ preventScroll: true });
  };
  const home = () => { if (!child) return; const c = child; child = null; $$('.s-row', root).forEach(r => r.setAttribute('aria-current', r === parent)); const a = move(c, [{ opacity: 1, transform: 'none' }, { opacity: 0, transform: 'scale(.96)' }], 160); if (a) a.onfinish = () => c.remove(); else c.remove(); };
  line.addEventListener('pointerdown', e => { if (e.button || menu) return; e.preventDefault(); unfold({ x: e.clientX, y: e.clientY }); });
  line.addEventListener('keydown', e => { if (['Enter', ' ', 'ArrowUp'].includes(e.key) && !menu) { e.preventDefault(); e.stopPropagation(); unfold(); } });
  const unfold = start => {
    fam.innerHTML = kids.map((k, i) => `<div class="nm" role="option" style="--i:${kids.length - i}"><b class="${k.ask ? 'ask' : ''}">${k.name}</b><i>${k.over ? 'Done' : k.ask ? 'Has a question' : k.doing}</i></div>`).join('');
    chat.classList.add('unfolded'); line.setAttribute('aria-expanded', true);
    menu = list(fam, kids.map((k, i) => { const el = $$('.nm', fam)[i]; return { el, name: k.name, take: () => openKid(k, el.getBoundingClientRect()) }; }), { at: start ? -1 : kids.length - 1, start, close: fold, key: (e, it) => !it && /^Arrow/.test(e.key) ? (menu.light(kids.length - 1), true) : false });
  };
  root.addEventListener('click', e => {
    const row = e.target.closest('.s-row'), opt = e.target.closest('.opt');
    if (row) { if (row === parent) home(); else openKid(kids.find(k => k.row === row)); }
    if (opt) { const kid = kids.find(k => k.ask); kid.ask = false; kid.doing = 'Editing settings/store.ts'; kid.done = `${opt.dataset.told} I’m changing the store to match.`; kid.row.dataset.s = 'work'; kid.row.querySelector('.mk').innerHTML = NINE; const card = $('.card', chat), a = move(card, [{ opacity: 1 }, { opacity: 0, transform: 'translateY(6px)' }], 160); if (a) a.onfinish = () => card.remove(); else card.remove(); }
  });
  root.addEventListener('pointerover', e => { const o = e.target.closest('.opt'); if (o) $$('.opt', root).forEach(x => x.classList.toggle('hot', x === o)); });
  kids.find(k => k.row.dataset.s === 'needs').ask = true; count();
}

/* ── The same chat on the phone ── */
{
  const scr = $('[data-phone]'), into = $('.in', scr), ask = $('.ask', scr), cmp = $('.cmp', scr);
  phoneDraw = chat => {
    const needs = chat.state === 'needs'; ask.hidden = !needs; $('.cmp > div', scr).textContent = needs ? 'Reply to deny with a note' : chat.state === 'work' ? 'Follow up…' : 'Message…';
    const who = $('.who', into); who.classList.toggle('needs', needs); $('.agent-logo', who).className = `agent-logo l-${chat.agent}`; $('span:last-child', who).textContent = needs ? 'Waiting for you' : chat.state === 'work' ? 'Working' : 'Done';
    $('span', cmp).innerHTML = `${logo(chat.agent)}${AGENTS[chat.agent].models?.[chat.model].join(' ') ?? AGENTS[chat.agent].name}`;
    const step = $('.step', into); step.innerHTML = chat.state === 'work' && !chat.answer ? chat.step : '';
    const end = $('.end', into), html = chat.answer && !needs ? chat.answer.map(p => `<p>${p}</p>`).join('') : ''; if (end.innerHTML !== html) end.innerHTML = html; into.scrollTop = 1e5;
  };
  ask.addEventListener('click', e => { const b = e.target.closest('[data-how]'); if (b) address.allow(b.dataset.how); });
}

// The parts of the home page you can touch, and the ones that play once when you reach them.
const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
const wait = ms => new Promise(done => setTimeout(done, ms));
const reach = (el, play, threshold = .45) => {
  const seen = new IntersectionObserver(([entry]) => { if (entry.isIntersecting) { seen.disconnect(); play(); } }, { threshold });
  seen.observe(el);
};
// Uneven but the same on every visit: 0 to 1 from two whole numbers (lowbias32, from Chris Wellons’ hash-prospector).
const lowbias32 = n => { n = Math.imul((n >>> 16) ^ n, 0x21f0aaad); n = Math.imul((n >>> 15) ^ n, 0xd35a2d97); return (n >>> 15) ^ n; };
const hash2 = (a, b) => (lowbias32(lowbias32(a) ^ b) >>> 0) / 0x100000000;

// A session row shows one state at a time, as in the app: needs you, working, finished, or how long ago.
const setState = (slot, state) => {
  if (slot.firstChild && slot.dataset.state === state) return;
  slot.dataset.state = state;
  const mark = document.createElement('span');
  if (state === 'needs') { mark.className = 'needs'; mark.textContent = 'Needs you'; }
  else if (state === 'working') { mark.className = 'loader'; mark.setAttribute('aria-label', 'Working'); mark.innerHTML = [0, 1, 2, 7, 4, 3, 6, 5, 4].map(i => `<i style="--i:${i}"></i>`).join(''); }
  else if (state === 'done') { mark.className = 'dot'; mark.setAttribute('aria-label', 'Finished'); }
  else mark.textContent = state;
  if (mark.ariaLabel) mark.setAttribute('role', 'img');
  slot.replaceChildren(mark);
};
for (const slot of $$('.state')) setState(slot, slot.dataset.state);

// The phone. Answering one session brings up the next that needs you, and the Mac’s rows keep up.
const phone = $('[data-phone]'), says = $('[data-says]');
const row = name => $(`[data-row="${name}"]`), rowState = (name, state) => setState($('.state', row(name)), state);
const show = name => {
  phone.dataset.phone = name;
  for (const screen of $$('[data-screen]', phone)) screen.hidden = screen.dataset.screen !== name;
  for (const one of $$('[data-row]')) one.toggleAttribute('aria-current', one === row(name));
};
phone.addEventListener('click', async event => {
  if (!event.target.closest('button')) return;
  const name = phone.dataset.phone, next = name === 'approve' ? 'ask' : 'chat';
  rowState(name, 'working');
  says.textContent = name === 'approve' ? 'Claude is working again. Codex has a question.' : 'Codex is working again.';
  await wait(650);
  show(next);
  if (next !== 'chat') return;
  await wait(4200); rowState('approve', 'done');
  await wait(1800); rowState('ask', 'done');
  await wait(3200); rowState('ask', 'needs'); rowState('approve', 'needs'); show('approve');
});

// The terminal works through its job a line at a time.
const lines = $('[data-types]');
if (!still) {
  lines.classList.add('typing');
  reach(lines, async () => { for (const line of lines.children) { line.classList.add('shown'); await wait(line.textContent.trim() ? line.querySelector('.ok') ? 620 : 260 : 60); } });
}

// The chat. The first message writes and sends itself. The second waits for you.
const chat = $('[data-chat]'), thread = $('.thread > div', chat), draft = $('[data-draft]', chat), send = $('[data-send]', chat), composer = draft.parentElement;
const EASE = 'cubic-bezier(.16, 1, .3, 1)';
// A message makes the thread taller. The browser says by how much after its own layout and before it draws,
// so the thread can start lower and rise without ever being measured mid-change.
let tall = 0, landed = null;
new ResizeObserver(([{ borderBoxSize: [{ blockSize }] }]) => {
  const by = blockSize - tall, then = landed;
  tall = blockSize; landed = null;
  if (!then) return;
  then(by);
  thread.animate({ transform: [`translateY(${by}px)`, 'none'] }, { duration: 520, easing: EASE });
}).observe(thread);
const push = (el, parent = thread, then = () => {}) => { landed = then; parent.append(el); };
const type = async bubble => {
  const [pill, rest] = [$('.pill', bubble).cloneNode(true), bubble.lastChild.textContent], name = pill.textContent;
  composer.classList.add('typing');
  for (let i = 0; i <= name.length; i++) { draft.textContent = '@' + name.slice(0, i); await wait(i ? 70 : 260); }
  const text = document.createTextNode('');
  draft.replaceChildren(pill, text);
  await wait(260);
  for (const letter of rest) { text.data += letter === ' ' ? '\u00a0' : letter; await wait(34); }
  text.data = rest;
  send.disabled = false;
};
const deliver = async (bubble, reply) => {
  const from = $('.pill', draft).getBoundingClientRect();
  send.disabled = true;
  composer.classList.remove('typing');
  draft.innerHTML = '<span class="hint">Message…</span>';
  push(bubble, thread, by => {
    const to = $('.pill', bubble).getBoundingClientRect();
    bubble.animate([{ transform: `translate(${from.left - to.left}px, ${from.top - to.top - by}px)`, backgroundColor: 'transparent' }, {}], { duration: 520, easing: EASE });
  });
  await wait(700);
  const who = $('.who', reply), [head, body] = [who.lastChild, reply.lastElementChild], worked = head.data;
  body.remove(); head.data = 'Working'; who.insertAdjacentHTML('beforeend', '<span class="state"></span>'); setState($('.state', who), 'working');
  push(reply);
  await wait(1900);
  head.data = worked; $('.state', who).remove();
  let count = 0;
  const words = node => node.nodeType === 3 ? node.data.split(/(?<= )/).map(word => { const one = document.createElement('span'); one.className = 'word'; one.style.setProperty('--i', count++); one.textContent = word; return one; }) : (node.classList.add('word'), node.style.setProperty('--i', count++), [node]);
  body.replaceChildren(...[...body.childNodes].flatMap(words));
  push(body, reply);
  await wait(count * 34 + 400);
};
if (!still) {
  const [ask, review, then, fixed] = [...thread.children].slice(2);
  for (const later of [ask, review, then, fixed]) later.remove();
  chat.classList.add('live');
  reach(chat, async () => {
    await wait(700); await type(ask); await wait(650); await deliver(ask, review);
    await wait(500); await type(then);
    send.addEventListener('click', () => deliver(then, fixed), { once: true });
  }, .6);
}

// The job. The first session starts the others, and you can open any of them while they run.
const tree = $('[data-tree]'), rows = $$('[data-open]', tree), pane = name => $(`[data-pane="${name}"]`, tree), opener = name => $(`[data-open="${name}"]`, tree);
let chosen = false;
const open = name => {
  for (const one of rows) one.setAttribute('aria-pressed', one.dataset.open === name);
  for (const one of $$('[data-pane]', tree)) one.hidden = one.dataset.pane !== name;
};
for (const one of rows) one.addEventListener('click', () => { chosen = true; open(one.dataset.open); });
const work = async (name, pace) => {
  const slot = $('.state', opener(name));
  setState(slot, 'working');
  for (const step of $$('.steps li', pane(name))) {
    step.classList.remove('off');
    if (step.dataset.starts) { opener(step.dataset.starts).parentElement.classList.remove('off'); crew.push(work(step.dataset.starts, { search: 1700, sync: 1500, settings: 1900 }[step.dataset.starts])); }
    await wait(pace);
  }
  if (name === 'all') { if (!chosen) open('search'); await Promise.all(crew); if (!chosen) open('all'); await wait(900); }
  $('.result', pane(name)).classList.remove('off');
  setState(slot, 'done');
};
const crew = [];
if (!still) {
  for (const one of $$('.steps li, .result, .twigs > div', tree)) one.classList.add('off');
  setState($('.state', opener('all')), 'working');
  reach(tree, async () => { await wait(500); work('all', 620); }, .6);
}

// The sheet. Claude glides to the next empty cell, clicks, and types, on Diri’s own spring (stiffness 300, damping 30).
const desk = $('[data-desk]');
const SPRING = `linear(${Array.from({ length: 31 }, (_, i) => { const t = i / 30 * .45, w = 8.66; return (i === 30 ? 1 : 1 - Math.exp(-15 * t) * (Math.cos(w * t) + 15 / w * Math.sin(w * t))).toFixed(4); }).join()})`;
let deskInView = false;
new IntersectionObserver(([entry]) => { deskInView = entry.isIntersecting; }).observe(desk);
const fillIn = async (name, pause) => {
  const hand = $(`[data-pointer="${name}"]`, desk), ring = $('i', hand), cells = $$(`[data-by="${name}"]`, desk), words = cells.map(cell => cell.textContent);
  let at = null;
  for (;;) {
    for (const cell of cells) { cell.textContent = ''; cell.classList.remove('hit'); }
    await wait(pause);
    for (const [i, cell] of cells.entries()) {
      while (document.hidden || !deskInView) await wait(400);
      const box = cell.getBoundingClientRect(), base = desk.getBoundingClientRect();
      const to = `translate(${box.left - base.left + box.width * ((box.width < 150 ? .66 : .34) + .12 * (i * 7 % 5) / 5)}px, ${box.top - base.top + box.height * .55}px)`;
      if (at) hand.animate({ transform: [at, to] }, { duration: 450, easing: SPRING });
      hand.style.transform = at = to; hand.classList.add('on');
      await wait(430);
      ring.animate({ opacity: [.9, 0], scale: [.3, 1.4] }, { duration: 280, easing: 'ease-out' }); cell.classList.add('hit');
      await wait(240);
      for (const [j, letter] of [...words[i]].entries()) { cell.textContent += letter; await wait(55 + 40 * hash2(i + 1, j)); }
      await wait(260 + pause * .4);
    }
    await wait(1200); hand.classList.remove('on'); at = null;
    await wait(6000);
  }
};
if (!still) fillIn('claude', 300);

// The day. It passes on its own until you take the hand, and carries on a little after you let go.
const day = $('[data-day]'), now = $('.now', day), clock = $('output', now), ticks = $$('.ticks i', day);
const runs = $$('.runs li').map(li => ({ li, from: li.dataset.at * 60, long: +li.dataset.for, when: $('.when', li), said: '' }));
const hhmm = m => `${Math.floor(m / 60) % 24}:${String(Math.floor(m % 60)).padStart(2, '0')}`;
let minute = 510, aim = 510, said = '', held = still, resume = 0, inView = false, frame = 0, last = 0;
const drawDay = () => {
  now.style.setProperty('--t', minute / 1440);
  const time = hhmm(minute);
  if (time !== said) { said = clock.value = time; day.setAttribute('aria-valuenow', Math.floor(minute)); day.setAttribute('aria-valuetext', time); }
  for (const [i, tick] of ticks.entries()) {
    const far = (i * 15 - minute) / 52, lift = Math.exp(-far * far), hour = i % 4 === 0;
    tick.style.transform = `scaleY(${(hour ? .3 : .14) + lift * (hour ? .56 : .72)})`; tick.style.opacity = (hour ? .4 : .22) + lift * .55;
  }
  for (const run of runs) {
    const done = Math.min(1, Math.max(0, (minute - run.from) / run.long)), say = done <= 0 ? run.when.dataset.when : done < 1 ? 'Working' : `Finished in ${run.long} min`;
    run.li.style.setProperty('--done', done);
    if (say === run.said) continue;
    run.said = say; run.when.textContent = say;
    if (done <= 0) continue;
    run.when.insertAdjacentHTML('afterbegin', '<span class="state"></span>'); setState($('.state', run.when), done < 1 ? 'working' : 'done');
  }
};
// Runs only while something moves: the day passing, or the hand catching up with you.
const passDay = at => {
  const gone = Math.min(50, Math.max(0, at - last)); last = at; frame = 0;
  if (!held) aim += gone * .024;
  if (aim >= 1440) { aim = 0; minute = 0; }
  minute = still || Math.abs(aim - minute) < .05 ? aim : minute + (aim - minute) * (1 - Math.exp(-gone / 45));
  drawDay();
  if (!held || minute !== aim) frame = requestAnimationFrame(passDay);
};
const wake = () => { if (inView && !frame) { last = performance.now(); frame = requestAnimationFrame(passDay); } };
const hold = () => { held = true; clearTimeout(resume); wake(); };
const letGo = after => { if (!still) resume = setTimeout(() => { held = false; wake(); }, after); };
const grab = event => { const box = day.getBoundingClientRect(); aim = Math.min(1439, Math.max(0, (event.clientX - box.left) / box.width * 1440)); hold(); };
day.addEventListener('pointerdown', event => { day.setPointerCapture(event.pointerId); grab(event); });
day.addEventListener('pointermove', event => { if (day.hasPointerCapture(event.pointerId)) grab(event); });
day.addEventListener('lostpointercapture', () => { hold(); letGo(2200); });
day.addEventListener('keydown', event => {
  const by = { ArrowRight: 15, ArrowUp: 15, ArrowLeft: -15, ArrowDown: -15, PageUp: 60, PageDown: -60 }[event.key];
  const to = event.key === 'Home' ? 0 : event.key === 'End' ? 1439 : by ? aim + by : null;
  if (to === null) return;
  event.preventDefault(); aim = Math.min(1439, Math.max(0, to)); hold(); letGo(6000);
});
drawDay();
new IntersectionObserver(([entry]) => { inView = entry.isIntersecting; if (inView) return wake(); cancelAnimationFrame(frame); frame = 0; }, { threshold: .2 }).observe(day);

// The note. Claude ticks one while you read. The rest is yours: tick, type, Return for a new line.
const note = $('[data-note]'), list = $('ul', note);
const tick = (item, on) => $('button', item).setAttribute('aria-checked', on);
const editable = item => {
  const text = $('.text', item);
  text.contentEditable = 'true'; try { text.contentEditable = 'plaintext-only'; } catch {}
  text.setAttribute('role', 'textbox'); text.setAttribute('aria-label', 'To-do'); text.spellcheck = false;
};
const caret = (text, end) => { text.focus(); const range = document.createRange(); range.selectNodeContents(text); range.collapse(!end); const at = getSelection(); at.removeAllRanges(); at.addRange(range); };
for (const item of list.children) editable(item);
list.addEventListener('click', event => { const item = event.target.closest('button')?.parentElement; if (item) tick(item, $('button', item).getAttribute('aria-checked') !== 'true'); });
list.addEventListener('keydown', event => {
  const text = event.target.closest('.text'), item = text?.closest('li');
  if (!item || event.isComposing) return;
  if (event.key === 'Enter') {
    event.preventDefault();
    if (!text.textContent || list.children.length > 11) return;
    const next = item.cloneNode(true);
    $('.by', next)?.remove(); next.removeAttribute('data-claude'); $('.text', next).textContent = ''; tick(next, false); editable(next);
    item.after(next); caret($('.text', next));
    if (!still) next.animate({ opacity: [0, 1], translate: ['0 -6px', '0 0'] }, { duration: 220, easing: EASE });
  } else if (event.key === 'Backspace' && !text.textContent && list.children.length > 1) {
    event.preventDefault();
    const near = item.previousElementSibling ?? item.nextElementSibling;
    item.remove(); caret($('.text', near), true);
  }
});
const claude = $('[data-claude]', note);
const done = () => { tick(claude, true); $('.by', claude).classList.add('shown'); };
if (still) done(); else reach(note, async () => { await wait(1600); if (claude.isConnected) done(); }, .6);

// The parts of the home page you can touch, and the ones that play once when you reach them.
const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
const wait = ms => new Promise(done => setTimeout(done, ms));
const reach = (el, play, threshold = .45) => {
  const seen = new IntersectionObserver(([entry]) => { if (entry.isIntersecting) { seen.disconnect(); play(); } }, { threshold });
  seen.observe(el);
};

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
const push = el => {
  const before = thread.offsetHeight;
  thread.append(el);
  const by = thread.offsetHeight - before;
  return thread.animate({ transform: [`translateY(${by}px)`, 'none'] }, { duration: 520, easing: EASE });
};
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
  send.disabled = true;
  const from = $('.pill', draft).getBoundingClientRect();
  composer.classList.remove('typing');
  draft.innerHTML = '<span class="hint">Message…</span>';
  const rise = push(bubble); rise.pause();
  const to = $('.pill', bubble).getBoundingClientRect(); rise.play();
  bubble.animate({ transform: [`translate(${from.left - to.left}px, ${from.top - to.top}px)`, 'none'], backgroundColor: ['transparent', getComputedStyle(bubble).backgroundColor] }, { duration: 520, easing: EASE });
  await wait(700);
  const who = $('.who', reply), [head, body] = [who.lastChild, reply.lastElementChild], worked = head.data;
  body.remove(); head.data = 'Working'; who.insertAdjacentHTML('beforeend', '<span class="state"></span>'); setState($('.state', who), 'working');
  push(reply);
  await wait(1900);
  head.data = worked; $('.state', who).remove();
  let count = 0;
  const words = node => node.nodeType === 3 ? node.data.split(/(?<= )/).map(word => { const one = document.createElement('span'); one.className = 'word'; one.style.setProperty('--i', count++); one.textContent = word; return one; }) : (node.classList.add('word'), node.style.setProperty('--i', count++), [node]);
  body.replaceChildren(...[...body.childNodes].flatMap(words));
  const before = thread.offsetHeight; reply.append(body);
  thread.animate({ transform: [`translateY(${thread.offsetHeight - before}px)`, 'none'] }, { duration: 520, easing: EASE });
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

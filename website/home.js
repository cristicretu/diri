// The parts of the home page you can touch, and the ones that play once when you reach them.
const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
const wait = ms => new Promise(done => setTimeout(done, ms));
const reach = (el, play, threshold = .45) => {
  const seen = new IntersectionObserver(([entry]) => { if (entry.isIntersecting) { seen.disconnect(); play(); } }, { threshold });
  seen.observe(el);
};

// The phone. An agent in the scene waits until you answer, the way a real one does.
const phone = $('[data-phone]'), says = $('[data-says]');
const SAYS = { approve: says.textContent, ask: 'Another one has a question. Pick an answer.', chat: 'And it’s back to work.' };
const show = name => {
  phone.dataset.phone = name; says.textContent = SAYS[name];
  for (const screen of $$('[data-screen]', phone)) screen.hidden = screen.dataset.screen !== name;
  document.dispatchEvent(new CustomEvent('diri:phone', { detail: name !== 'chat' }));
};
phone.addEventListener('click', async event => {
  if (!event.target.closest('button')) return;
  const next = phone.dataset.phone === 'approve' ? 'ask' : 'approve';
  show('chat');
  await wait(5200);
  show(next);
});

// The terminal works through its job a line at a time.
const lines = $('[data-types]');
if (!still) {
  lines.classList.add('typing');
  reach(lines, async () => { for (const line of lines.children) { line.classList.add('shown'); await wait(line.textContent.trim() ? line.querySelector('.ok') ? 620 : 260 : 60); } });
}

// The conversation arrives in order.
const turns = $('[data-turns]');
if (!still) {
  turns.classList.add('waiting');
  reach(turns, async () => { for (const turn of turns.children) { turn.classList.add('shown'); await wait(turn.matches('.me') ? 700 : 1300); } }, .25);
}

// The note. Claude ticks one while you read; the rest are yours.
const tick = (item, on) => item.setAttribute('aria-pressed', on);
for (const item of $$('.note li button')) item.addEventListener('click', () => tick(item, item.getAttribute('aria-pressed') !== 'true'));
const claude = $('[data-claude]');
const done = () => { tick(claude, true); claude.nextElementSibling.classList.add('shown'); };
if (still) done(); else reach($('.note'), async () => { await wait(1600); done(); }, .6);

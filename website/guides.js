// Copy buttons on example prompts, and the masthead's scrolled state.
for (const button of document.querySelectorAll('.prompt-copy')) {
  button.addEventListener('click', async () => {
    const text = button.parentElement.querySelector('p').textContent;
    try { await navigator.clipboard.writeText(text); button.textContent = 'Copied'; }
    catch { button.textContent = 'Select to copy'; }
    setTimeout(() => { button.textContent = 'Copy'; }, 1600);
  });
}
const masthead = document.querySelector('.site-header');
if (masthead) {
  const sync = () => masthead.classList.toggle('scrolled', scrollY > 8);
  addEventListener('scroll', sync, { passive: true });
  sync();
}

// What's new in 2.0: one session, shown as a terminal or a chat. The lines move between the two.
const same = document.querySelector('[data-same]');
if (same) {
  const buttons = [...same.querySelectorAll('[data-to]')];
  const still = matchMedia('(prefers-reduced-motion: reduce)');
  const show = view => {
    if (same.dataset.view === view) return;
    const swap = () => {
      same.dataset.view = view;
      for (const button of buttons) button.setAttribute('aria-pressed', String(button.dataset.to === view));
    };
    if (still.matches || !document.startViewTransition) return swap();
    document.documentElement.classList.add('swapping');
    document.startViewTransition(swap).finished.finally(() => document.documentElement.classList.remove('swapping'));
  };
  let touched = false;
  for (const button of buttons) button.addEventListener('click', () => { touched = true; show(button.dataset.to); });
  same.classList.add('ready');
  // It switches once by itself when you reach it, so the idea is clear without pressing anything.
  if (!still.matches) {
    const seen = new IntersectionObserver(([entry]) => {
      if (!entry.isIntersecting) return;
      seen.disconnect();
      setTimeout(() => { if (!touched) show('chat'); }, 1600);
    }, { threshold: .7 });
    seen.observe(same.querySelector('.same-sheet'));
  }
}

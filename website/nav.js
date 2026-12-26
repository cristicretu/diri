// Runs before the first paint, on every page, so nothing shows up late when you move around the site.
(() => {
  const html = document.documentElement;
  // Homebrew casks are macOS only, so install boxes show the brew line on Macs. iPads can report a Mac, so touch screens are excluded.
  html.classList.toggle('is-mac', /mac/i.test(navigator.userAgentData?.platform ?? navigator.platform ?? '') && navigator.maxTouchPoints < 2);
  // The home page waits for home.js to lay it out. If that never happens, it shows as a plain page.
  html.classList.add('js');
  addEventListener('load', () => { if (!html.classList.contains('ready')) html.classList.remove('js'); });
  // The star count from an earlier page. stats.js fetches it the first time. (The home page does not use --stars.)
  if (location.pathname !== '/') try {
    const stars = JSON.parse(sessionStorage.getItem('diri.stars'))?.value;
    if (Number.isSafeInteger(stars)) { html.style.setProperty('--stars', `"${stars >= 1000 ? `${(stars / 1000).toFixed(stars >= 10000 ? 0 : 1).replace(/\.0$/, '')}k` : stars}"`); html.classList.add('has-stars'); }
  } catch {}

  // Fetch a page as soon as the pointer or the keyboard reaches its link.
  if (navigator.connection?.saveData) return;
  const asked = new Map();
  const ahead = event => {
    const link = event.target.closest?.('a[href]');
    if (!link || link.origin !== location.origin || link.pathname === location.pathname || /\.\w{2,4}$/.test(link.pathname)) return;
    if (performance.now() - (asked.get(link.pathname) ?? -Infinity) < 5e4) return;
    asked.set(link.pathname, performance.now());
    fetch(link.pathname).catch(() => asked.delete(link.pathname));
  };
  for (const type of ['pointerover', 'focusin']) document.addEventListener(type, ahead, { passive: true });
})();

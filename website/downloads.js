const repository = 'https://github.com/cristicretu/diri';
// GitHub's `latest` release stays on Diri 1.0 (v0.12.0) for good, because installed 1.0 copies
// read their update feeds from it. Diri 2 releases are tagged odin-vX.Y.Z, so list the releases
// and take the newest published one with that tag.
export const releasesAPI = 'https://api.github.com/repos/cristicretu/diri/releases?per_page=30';
const releaseTag = /^odin-v\d+\.\d+\.\d+$/;

export function isDownloadRelease(release) {
  return Boolean(release) && release.draft === false && release.prerelease === false
    && typeof release.tag_name === 'string' && releaseTag.test(release.tag_name);
}

// GitHub lists releases newest first, but compare versions so a late upload of an
// older patch can't take over.
export function pickRelease(releases) {
  if (!Array.isArray(releases)) return null;
  const parts = release => release.tag_name.slice('odin-v'.length).split('.').map(Number);
  return releases.filter(isDownloadRelease).reduce((best, release) => {
    if (!best) return release;
    const [a, b] = [parts(release), parts(best)];
    const order = a.findIndex((n, i) => n !== b[i]);
    return order >= 0 && a[order] > b[order] ? release : best;
  }, null);
}

// Match the desktop packages produced by diri-odin's release workflow (docs/releasing.md).
// Helpers, updater metadata, signatures, and incomplete uploads aren't installers.
export function releaseDownloads(release) {
  if (!isDownloadRelease(release) || !Array.isArray(release.assets)) return null;
  const version = release.tag_name.slice('odin-v'.length);
  const tag = encodeURIComponent(release.tag_name);
  const formats = [
    { name: `diri-${version}-mac.dmg`, label: 'macOS · DMG' },
    { name: `diri-${version}-mac.zip`, label: 'macOS · ZIP' },
    // The AppImage is named by machine (x86_64, aarch64) and the Debian package
    // by Debian architecture (amd64, arm64).
    { name: `diri_${version}_x86_64.AppImage`, label: 'Linux · x86_64 AppImage' },
    { name: `diri_${version}_amd64.deb`, label: 'Linux · x86_64 Debian package' },
    { name: `diri_${version}_aarch64.AppImage`, label: 'Linux · arm64 AppImage' },
    { name: `diri_${version}_arm64.deb`, label: 'Linux · arm64 Debian package' },
    { name: `diri-${version}-windows-x86_64-setup.exe`, label: 'Windows · x86_64 installer' },
    { name: `diri-${version}-windows-x86_64.zip`, label: 'Windows · x86_64 ZIP' },
  ];
  const downloads = formats.flatMap(format => {
    const url = `${repository}/releases/download/${tag}/${format.name}`;
    const asset = release.assets.find(asset => asset?.name === format.name
      && asset.state === 'uploaded' && Number.isSafeInteger(asset.size) && asset.size > 0
      && asset.browser_download_url === url);
    return asset ? [{ ...format, url }] : [];
  });
  return { version, notes: `${repository}/releases/tag/${tag}`, downloads };
}

export async function loadRelease(fetchRelease = globalThis.fetch) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 5000);
  try {
    const response = await fetchRelease(releasesAPI, {
      headers: { Accept: 'application/vnd.github+json' },
      credentials: 'omit',
      signal: controller.signal,
    });
    if (!response.ok) return null;
    return releaseDownloads(pickRelease(await response.json()));
  } catch {
    // The initial HTML remains usable without JavaScript, network access, or API quota.
    return null;
  } finally {
    clearTimeout(timeout);
  }
}

// The file for the visitor's own system. Null on a phone, and anywhere else Diri doesn't run.
export function pickDownload(downloads, { userAgent = '', platform = '', maxTouchPoints = 0 } = {}) {
  const system = /android|iphone|ipad/i.test(userAgent) ? null
    : /mac/i.test(platform) ? (maxTouchPoints < 2 ? ['macOS', '-mac.dmg'] : null) // an iPad can say it is a Mac
    : /win/i.test(platform) ? ['Windows', '-setup.exe']
    : /linux/i.test(platform) ? ['Linux', /aarch64|arm/i.test(platform) ? '_aarch64.AppImage' : '_x86_64.AppImage'] : null;
  const file = system && downloads.find(asset => asset.name.endsWith(system[1]));
  return file ? { ...file, system: system[0] } : null;
}

// Install command or note shown under the primary download button on the home page.
export function installOption({ userAgent = '', platform = '', maxTouchPoints = 0 } = {}) {
  const mobile = /android|iphone|ipad/i.test(userAgent) || (/mac/i.test(platform) && maxTouchPoints >= 2);
  if (!mobile && /win/i.test(platform)) {
    return { system: 'Windows', note: 'Signed x86_64 installer', link: { href: '/docs/install/', text: 'Install options' } };
  }
  if (!mobile && /linux/i.test(platform)) {
    return { system: 'Linux', command: 'nix run github:cristicretu/diri', label: 'Copy Nix run command', link: { href: '/docs/install/', text: 'AppImage & .deb' } };
  }
  return { system: 'macOS', command: 'brew install --cask diri', label: 'Copy Homebrew install command' };
}

function bindCopy(button, command) {
  let reset;
  button.addEventListener('click', async () => {
    const state = button.querySelector('.cmd-state');
    try {
      await navigator.clipboard.writeText(command);
    } catch {
      return;
    }
    button.dataset.copied = '';
    if (state) state.textContent = 'Copied';
    clearTimeout(reset);
    reset = setTimeout(() => {
      delete button.dataset.copied;
      if (state) state.textContent = 'Copy';
    }, 1600);
  });
}

export function initInstallCommand(document, visitor = globalThis.navigator) {
  const container = document.querySelector('#install-cmd');
  if (!container) return;
  const option = installOption(visitor);
  const existing = container.querySelector('.cmd-copy');
  if (option.command && !option.link && existing?.dataset.copy === option.command) {
    bindCopy(existing, option.command);
    return;
  }
  container.textContent = '';
  if (option.command) {
    const button = document.createElement('button');
    button.className = 'cmd-copy';
    button.type = 'button';
    button.dataset.copy = option.command;
    button.setAttribute('aria-label', option.label);
    const code = document.createElement('code');
    code.textContent = option.command;
    const state = document.createElement('span');
    state.className = 'cmd-state';
    state.setAttribute('aria-live', 'polite');
    state.textContent = 'Copy';
    button.append(code, state);
    bindCopy(button, option.command);
    container.append(button);
  } else if (option.note) {
    const note = document.createElement('span');
    note.textContent = option.note;
    container.append(note);
  }
  if (option.link) {
    const link = document.createElement('a');
    link.className = 'cmd-link';
    link.href = option.link.href;
    link.textContent = option.link.text;
    container.append(link);
  }
}

export async function initDownloads(document, fetchRelease, visitor = globalThis.navigator) {
  initInstallCommand(document, visitor);
  const primary = document.querySelector('#download-primary');
  if (!primary) return;
  const release = await loadRelease(fetchRelease), file = release && pickDownload(release.downloads, visitor);
  if (!file) return;
  primary.href = file.url;
  primary.querySelector('.button-label').textContent = `Download for ${file.system}`;
  primary.setAttribute('aria-label', `Download for ${file.system}, Diri ${release.version}`);
}

if (typeof document !== 'undefined') {
  const start = () => {
    const run = () => void initDownloads(document);
    typeof requestIdleCallback === 'function' ? requestIdleCallback(run, { timeout: 1000 }) : setTimeout(run, 0);
  };
  if (document.readyState === 'complete') start(); else addEventListener('load', start, { once: true });
}

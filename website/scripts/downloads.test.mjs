import assert from 'node:assert/strict';
import { test } from 'node:test';
import { pickDownload, installOption, releasesAPI, loadRelease, pickRelease, releaseDownloads } from '../downloads.js';

const installers = version => [
  `diri-${version}-mac.dmg`, `diri-${version}-mac.zip`,
  `diri_${version}_x86_64.AppImage`, `diri_${version}_amd64.deb`,
  `diri_${version}_aarch64.AppImage`, `diri_${version}_arm64.deb`,
  `diri-${version}-windows-x86_64-setup.exe`, `diri-${version}-windows-x86_64.zip`,
];

function fixture(version = '2.0.1', tag = `odin-v${version}`) {
  return {
    tag_name: tag, draft: false, prerelease: false,
    assets: [
      ...installers(version),
      'odin-release.json', 'SHA256SUMS-linux-windows', `diri_${version}_amd64.deb.sigstore.json`,
    ].map(name => ({
      name, state: 'uploaded', size: 1024,
      browser_download_url: `https://github.com/cristicretu/diri/releases/download/${tag}/${name}`,
    })),
  };
}

test('resolves macOS, Linux and Windows installers, excluding metadata and signatures', () => {
  const result = releaseDownloads(fixture());
  assert.equal(result.version, '2.0.1');
  assert.equal(result.notes, 'https://github.com/cristicretu/diri/releases/tag/odin-v2.0.1');
  assert.deepEqual(result.downloads.map(asset => asset.label), [
    'macOS · DMG', 'macOS · ZIP',
    'Linux · x86_64 AppImage', 'Linux · x86_64 Debian package',
    'Linux · arm64 AppImage', 'Linux · arm64 Debian package',
    'Windows · x86_64 installer', 'Windows · x86_64 ZIP',
  ]);
  assert.equal(pickDownload(result.downloads, { platform: 'MacIntel' }).name, 'diri-2.0.1-mac.dmg');
});

test('follows a new release without a hardcoded version or download URL', () => {
  const result = releaseDownloads(fixture('2.20.3'));
  assert.equal(result.version, '2.20.3');
  assert.ok(result.downloads.every(asset => asset.url.includes('/odin-v2.20.3/')));
});

test('only offers packages present in this release', () => {
  const release = fixture();
  release.assets = release.assets.slice(0, 2);
  assert.equal(releaseDownloads(release).downloads.length, 2);
  release.assets = release.assets.slice(1);
  assert.equal(pickDownload(releaseDownloads(release).downloads, { platform: 'MacIntel' }), null);
  release.assets = [];
  assert.deepEqual(releaseDownloads(release).downloads, []);
});

test('rejects draft, prerelease, Diri 1.0, and malformed release data', () => {
  for (const release of [null, {}, [], { ...fixture(), draft: true },
    { ...fixture(), prerelease: true }, { ...fixture(), tag_name: 'odin-v2.0.1-beta.1' },
    { ...fixture(), tag_name: 'v0.12.0' }, { ...fixture(), tag_name: 'v2.0.1' },
    { ...fixture(), tag_name: 'odin-latest' }, { ...fixture(), tag_name: '../main' },
    { ...fixture(), tag_name: 7 }, { ...fixture(), assets: null }]) {
    assert.equal(releaseDownloads(release), null);
  }
});

test('rejects incomplete, empty, mismatched, or untrusted asset URLs', () => {
  for (const change of [
    { state: 'new' }, { size: 0 }, { size: -1 },
    { browser_download_url: 'https://example.com/diri-2.0.1-mac.dmg' },
    { browser_download_url: 'javascript:alert(1)' },
    { browser_download_url: 'https://github.com/other/diri/releases/download/odin-v2.0.1/diri-2.0.1-mac.dmg' },
    { browser_download_url: 'https://github.com/cristicretu/diri/releases/download/odin-v2.0.0/diri-2.0.1-mac.dmg' },
  ]) {
    const release = fixture();
    release.assets = [null, { ...release.assets[0], ...change }];
    assert.deepEqual(releaseDownloads(release).downloads, []);
  }
});

test('picks the newest published Diri 2 release, never Diri 1.0 or a pilot', () => {
  const list = [
    { ...fixture('2.1.0'), draft: true },
    { ...fixture('2.0.9'), prerelease: true },
    fixture('0.12.0', 'v0.12.0'),
    fixture('2.0.1'),
    fixture('2.0.10'),
    { ...fixture('2.0.0'), tag_name: 'odin-latest' },
  ];
  assert.equal(pickRelease(list).tag_name, 'odin-v2.0.10');
  assert.equal(pickRelease([fixture('0.12.0', 'v0.12.0'), { ...fixture(), prerelease: true }]), null);
  assert.equal(pickRelease([]), null);
  assert.equal(pickRelease({ message: 'API rate limit exceeded' }), null);
});

test('lists the public releases without credentials', async () => {
  const result = await loadRelease(async (url, options) => {
    assert.equal(url, releasesAPI);
    assert.equal(options.credentials, 'omit');
    assert.equal(options.headers.Authorization, undefined);
    assert.ok(options.signal instanceof AbortSignal);
    return Response.json([fixture('0.12.0', 'v0.12.0'), fixture()]);
  });
  assert.equal(result.version, '2.0.1');
});

test('preserves the HTML fallback when no Diri 2 release is published yet', async () => {
  assert.equal(await loadRelease(async () => Response.json([fixture('0.12.0', 'v0.12.0')])), null);
});

test('preserves the HTML fallback for API errors, invalid JSON, and network failure', async () => {
  for (const status of [403, 404, 429, 500]) {
    assert.equal(await loadRelease(async () => new Response('', { status })), null);
  }
  assert.equal(await loadRelease(async () => new Response('not json')), null);
  assert.equal(await loadRelease(async () => { throw new TypeError('offline'); }), null);
});

test('aborts a stalled lookup after five seconds', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  let signal;
  const pending = loadRelease(async (_url, options) => new Promise((_resolve, reject) => {
    signal = options.signal;
    signal.addEventListener('abort', () => reject(signal.reason), { once: true });
  }));
  t.mock.timers.tick(5000);
  assert.equal(await pending, null);
  assert.equal(signal.aborted, true);
});

test('the button offers the file for the visitor\'s system, and leaves the link alone elsewhere', () => {
  const { downloads } = releaseDownloads(fixture()), pick = visitor => pickDownload(downloads, visitor)?.name ?? null;
  assert.equal(pick({ platform: 'MacIntel' }), 'diri-2.0.1-mac.dmg');
  assert.equal(pick({ platform: 'Win32' }), 'diri-2.0.1-windows-x86_64-setup.exe');
  assert.equal(pick({ platform: 'Linux x86_64' }), 'diri_2.0.1_x86_64.AppImage');
  assert.equal(pick({ platform: 'Linux aarch64' }), 'diri_2.0.1_aarch64.AppImage');
  assert.equal(pick({ platform: 'Linux armv81', userAgent: 'Mozilla/5.0 (Linux; Android 16)' }), null);
  assert.equal(pick({ platform: 'iPhone', userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0)' }), null);
  assert.equal(pick({ platform: 'MacIntel', maxTouchPoints: 5 }), null);
  assert.equal(pick({ platform: 'FreeBSD amd64' }), null);
});

test('picks the right install command or note per operating system', () => {
  assert.equal(installOption({ platform: 'MacIntel' }).command, 'brew install --cask diri');
  assert.equal(installOption({ platform: 'Linux x86_64' }).command, 'nix run github:cristicretu/diri');
  assert.equal(installOption({ platform: 'Linux x86_64' }).link.href, '/docs/install/');
  assert.equal(installOption({ platform: 'Win32' }).command, undefined);
  assert.equal(installOption({ platform: 'Win32' }).note, 'Signed x86_64 installer');
  assert.equal(installOption({ platform: 'Win32' }).link.href, '/docs/install/');
  assert.equal(installOption({ platform: 'iPhone', userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0)' }).command, 'brew install --cask diri');
});

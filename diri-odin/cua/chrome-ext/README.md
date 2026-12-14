# Diri browser extension

Lets Diri agents work in the person's own Chromium-family browser (Chrome, Helium, Arc,
Brave, Edge), in background tabs where they are already signed in.

## How it connects

Native Messaging. `diri-cua browser-setup` writes `dev.diri.odin.json` into each installed
browser's user-level `NativeMessagingHosts` folder (no sudo), pointing at `diri-cua` and
allowing only this extension's id. When the extension starts, the browser launches
`diri-cua` as its host; the host listens on an owner-only socket in
`~/Library/Application Support/Diri Odin/browser/`, and each agent's `diri-cua mcp`
connects there. No open port, no stored secret, no polling: the open native port keeps the
service worker alive and the host sleeps in `poll`.

Each browser profile runs its own host, and the host works out its profile from Local State.
`cua_open` with `profile` uses only that profile: when it is not connected, Diri opens a window
for it with `--profile-directory` and puts the person's app back in front, or says what to do.
`browser-repair` (run at app launch) keeps the copied extension folder current, and an older
extension (1.4.0 or later) is asked to reload once per profile and version.

## What it may touch

- Tabs it opened for a chat (in a tab group named after the chat), and tabs the person
  allowed on Diri's approval card. Everything else is refused with `not_agent_tab`.
- Never cookies, passwords or history. Page contents are never logged.
- `<all_urls>` host access is needed because `scripting.executeScript` on a tab the agent
  opened is not a user gesture, so `activeTab` does not cover it.
- Page timers are hooked from the first line of each page in agent tabs, so a page that
  renders from a short timer is read after it renders. While agents have tabs open, a session
  rule adds `Server-Timing: diri-agent` to pages loaded in those tabs
  (`declarativeNetRequestWithHostAccess`, no extra permission prompt), and a small script runs
  at the start of every page and returns at once unless the page carries that mark. With no
  agent tabs neither exists.
- `debugger` is attached only for steps marked `trusted` and for screenshots, then detached;
  while attached the browser shows its "is debugging this browser" bar.

## Developing

`../build.sh` copies this folder to `../../build/cua/browser-extension` and writes
`diri-browser-extension.zip` for the Web Store (without `"key"`).
`../tests/ext_e2e.py` runs it against Chrome for Testing in a scratch profile. From `diri-odin/cua`,
after `./build.sh`:

```sh
DIRI_CUA_TEST_CHROME="/path/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
  python3 tests/ext_e2e.py
```

The `"key"` in `manifest.json` fixes the unpacked id to `fndhaeiakdmekljjlcpiphapgffeieha`.
A Web Store listing gets a different id, which must be added to `allowed_origins` in
`src/ext_setup.odin` and `EXT_ID` before release.

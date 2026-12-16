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
- `debugger` is attached only for real input and for screenshots, then detached; while attached
  the browser shows its "is debugging this browser" bar.
- The browser refuses the debugger on a page that holds another extension's frame, such as a
  password manager's menu. The tab in front is then captured as the window shows it. In a
  background tab, and for real input, that frame leaves the page until the command ends.

## Clicks

Clicks are page events, which some pages ignore. After a plain left click the extension watches
the page for up to 350 ms (2 s while a request or a short timer it started is still running):

- Anything changed, or the browser followed a link or sent a form: done, nothing is reported.
- Nothing changed: the click is sent once more as real input, with a note in the result.
- It may have done something (a request, a late timer, only the button's own look): not repeated.
  The note says so, and that `trusted:true` clicks again.

`trusted:true` uses real input from the start; `trusted:false` never repeats. Right and double
clicks, clicks in another site's frame, and clicks on canvas or video are never repeated.

## Developing

`../build.sh` copies this folder to `../../build/cua/browser-extension` and writes
`diri-browser-extension.zip` for the Web Store (without `"key"`).
`../tests/ext_e2e.py` runs it against Chrome for Testing in a scratch profile. From `diri-odin/cua`,
after `./build.sh`:

```sh
DIRI_CUA_TEST_CHROME="/path/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
  python3 tests/ext_e2e.py
```

`../tests/papercuts_e2e.py` takes the same variable. It covers waits, screenshots next to a
password manager's menu, checkboxes the page draws itself, and clicks the page ignores.

The `"key"` in `manifest.json` fixes the unpacked id to `fndhaeiakdmekljjlcpiphapgffeieha`.
A Web Store listing gets a different id, which must be added to `allowed_origins` in
`src/ext_setup.odin` and `EXT_ID` before release.

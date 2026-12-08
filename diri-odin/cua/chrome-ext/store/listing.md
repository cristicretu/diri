# Chrome Web Store listing (draft, not published)

Name: Diri

Summary (132 chars max):
Lets your Diri agents use your browser in background tabs, with your sign-ins, without taking over your screen.

Category: Productivity

Description:
Diri runs coding and computer-use agents on your Mac. With this extension, when an agent
needs a website it opens a background tab in your own browser, so the sites you are signed
in to work for it. Its tabs sit in a group named after the chat and never come to the front.

The agent can only use tabs it opened. To use one of yours, it asks first, in Diri, and you
allow or deny that tab.

The extension talks only to the Diri app on this Mac. It does not read cookies, passwords or
history, and sends nothing to any server.

Requires the Diri app.

Single purpose:
Let the Diri app's agents open and use background tabs in this browser.

Permission justifications:
- nativeMessaging: talk to the Diri app on this Mac; it is the only source of commands.
- tabs, tabGroups: open the agent's tabs in the background and group them under the chat's name.
- scripting and host access to all sites: read the page and click or type on tabs the agent
  opened or the person allowed. Sites are whatever the agent is asked to visit, so they
  cannot be listed ahead of time.
- debugger: send real (trusted) clicks and keys when a site ignores scripted ones, and take
  screenshots of background tabs. Attached only for that step, then detached.
- storage: remember which tabs belong to which chat until the browser closes.

Data use: no user data is collected or transmitted.

Before submitting:
1. Upload build/cua/diri-browser-extension.zip.
2. Screenshots (1280x800) and a 128x128 icon (icons/128.png).
3. Privacy policy URL.
4. After the first upload, copy the store's extension id into EXT_ID / allowed_origins and ship a Diri build with it.

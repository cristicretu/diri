# diri for iPhone

Start, monitor, and control Diri coding-agent sessions from an iPhone. The
native SwiftUI client can create local or preconfigured SSH sessions, send
prompts, answer agent questions, follow terminal output, and review tracked
changes.

The client talks to the phone gateway in Diri on the Mac
([`diri-odin/src/phone_*.odin`](../diri-odin/src/)), served by the Diri daemon over
your Tailscale network. Turn it on and pair in Settings › Phone access. It uses
port 7380 and the same pairing files as Diri 1.0's `diri-web`, so a phone paired
with 1.0 stays paired.

```
iPhone ──http──▶ Diri daemon (phone gateway) ──pty──▶ claude/codex
       (tailnet)
```

Requests are stateless, so after the phone changes networks the next successful
request reconnects the client.

## Build

The Xcode project is generated, not committed — edit `project.yml` instead.

```sh
brew install xcodegen
cd ios && xcodegen generate
open DiriPhone.xcodeproj
```

From the command line:

```sh
xcodebuild -project DiriPhone.xcodeproj -scheme DiriPhone \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

`Shared/` is compiled into the app and both extensions, `DiriShare` and
`DiriWidgets`. An unsigned simulator build runs the app and its tests, but has no
App Group and no shared keychain group, so there the widgets say "Connect your
Mac in diri" and the share sheet takes nothing. To try them in a simulator, sign
to run locally, which needs no account, and pair by pasting the link in the app
(`-endpoint` hands nothing to the extensions):

```sh
xcodebuild -project DiriPhone.xcodeproj -scheme DiriPhone \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
```

## Set up phone access (no terminal required)

1. Install a signed Diri iPhone build. Distribution is described below.
2. In Diri on the Mac, open **Settings → Phone access → Check this Mac**.
   Follow the install/sign-in/connect guidance, then check again. Diri only
   reads Tailscale's status; installation and VPN permissions stay in Tailscale.
3. On the iPhone, Diri's first page links to Tailscale in the App Store: sign
   in with the same account, allow the VPN configuration, and return to Diri.
   No exit node, Tailscale SSH, router changes or commands are needed.
4. On the Mac, **Enable phone access & show code**. On the phone, tap
   **Scan pairing code**. Or choose **Copy link** on the Mac and **Paste link**
   on the phone. A Tailscale network with its own access policy has to let the
   phone reach the Mac. Connection is verified before saving credentials in Keychain.
5. Keep Diri open and the Mac plugged in with its lid open. Diri prevents idle
   sleep while access is enabled; closing the lid or explicitly sleeping still
   disconnects the phone. The display can turn off.

The gateway is embedded in the Mac app, so there is no separate server binary
to install or launch. Its bind is Tailscale-only, not your public/LAN address.
With **Custom address** on, it binds `127.0.0.1:7380` instead and never looks for
Tailscale: a VPN app or proxy carries the phone's connections there, and the
pairing link names the address you typed. The shared code is always required then.
The [Tailscale CLI](https://tailscale.com/docs/reference/tailscale-cli?tab=macos)
is probed read-only with `TAILSCALE_BE_CLI=1`; Diri does not change VPN settings.
The pairing code controls all sessions exposed by this Mac: do not share it.
Turning access off closes existing connections. The code is kept owner-only
(`0600`) in Diri's application-support directory, so enabling again, or
relaunching Diri, keeps existing phones paired. **New pairing code** in the
same settings page replaces it and every phone must be paired again. Quitting
Diri turns access off.

On the phone, **New session** lets you choose this Mac or a configured SSH
host, a known project or a browsable folder, and an agent installed on that
computer. **Separate workspace** defaults to a fresh worktree from `main`.
The base must already exist on the selected computer; no implicit fetch/pull
or fallback to the currently checked-out feature branch occurs. Use **Branch
options** for a different base. The original checkout is left unchanged.
Remote SSH hosts and agent login should first be initialized from the Mac.

The session menu offers **Review changes** (tracked diff against HEAD), **Fit
text to width** and **Resize session to this phone**. Once resized, the same
item reads **Resize back to Mac**: the Mac sizes the terminal to its own pane
again (`/api/session/<id>/refit`). Network errors preserve
the prompt draft. Mutations are never automatically retried: after a dropped
connection, inspect the session before sending or starting again.

Below a session's changes are its branch and what the Mac says it allows now:
commit, push, open a pull request, or read the one it has. A pull request's page
shows its checks and review threads, answers them, and merges the commit that was
read. These requests carry an id, so one is sent again after a dropped connection
and still happens once (`diri-odin/src/phone_ship.odin`). Only repositories on the
Mac itself have them, and only github.com pull requests have a page.

## Sidebar

The list mirrors the Mac's sidebar: project headers that fold, then each
project's sessions in the order the Mac draws them (`/api/sessions` carries
the Mac's computed order as `sidebar`, and an SSE `sidebar` event announces a
reorder there). Each row leads with the agent's logo, faint while it has
nothing to say, and ends with the Mac's mark (`row_marks.odin`): nine dots while
it works, a speech bubble when it asks, a red "!" when it failed, a green dot
when it finished unseen. The rows hold no status words; VoiceOver says them.
While the Mac sorts by hand (Custom order), hold a row or project header and
choose **Reorder…** to drag projects, or sessions among their siblings; each
drop is written to the Mac's order as a drag there would be.

## Message box

Laid out as the Mac's composer (`composer_split.odin`, `model_line.odin`): the
words and one button in the box, the model and the permission under it. The
button stops the agent while the box is empty and sends once something is typed;
while the agent works, that waits its turn, and holding the button offers
**Steer now**. Where the row is short of room, the permission's word shortens,
then the model's level goes, then the permission moves into the model's menu.

`Shared/ModelTitle.swift` names models as the Mac's picker does ("Neon 4", not
"Gemini Neon"). Its cases are those of `model_line_tests.odin`; change both.

## Notes

A Diri note opens as a document, not a terminal (`/api/session/<id>/note`).
The Markdown is styled in place while you type: headings, emphasis, to-dos
(tap a box to tick it), quotes, code and `[[note links]]`. Return continues a
list. The key bar above the keyboard writes Markdown instead of terminal keys.
Edits save shortly after typing stops. A save is compare-and-swap against the
version the phone loaded, so a note changed on the Mac meanwhile asks which
version to keep instead of being overwritten. An untouched note follows edits
made on the Mac. **New note** (the pencil beside **+**) creates one in a
project on the Mac.

## Terminal

A session opens on its terminal, drawn from the gateway's grid stream
(`/grid`, `/history`, `/stream`; see `Terminal/GridModel.swift`): colours,
bold/dim/italic/underline/inverse/strike, the cursor, and wide characters
placed on the cell grid. It is a `UIScrollView` of recycled line layers drawn
with Core Text; a layer is redrawn only when its line changes.

A full-screen program (Claude Code, Codex, `less`, `vim`) runs on the
alternate screen and keeps no scrollback here, so a swipe over it becomes
wheel notches (`/api/session/<id>/scroll`), as a Mac trackpad's would. The
Engine encodes them for the program's mouse mode, or as arrow keys under
alternate scroll.

Scrollback lives in an on-device cache (`LineCache`, 256-line pages, 40k lines,
least-recently-used pages evicted). The newest 10k lines are fetched on open,
and while scrolling the pages ahead of the fling are requested, up to four at a
time. Scrolling never waits for the network: an uncached line draws blank
until its page lands. Only the session on screen streams; the last eight keep
their cache and scroll position for switching back.

The session keeps its own columns. With no size chosen, text is scaled to fit
them (down to 7.5 pt, then the view scrolls sideways); pinch sets a size that
sticks. **Resize session to this phone** is the only path that calls
`/resize`. An older gateway without the stream falls back to polling `/screen`
as plain text.

Tapping the terminal (or the keyboard button) types straight into the PTY via
`/input`. The row above the keyboard has esc, tab, a sticky ctrl, arrows, `/`
and `|`. A hardware keyboard sends ctrl and option combos, arrows, esc and
tab; ⌘V pastes (bracketed when the program asked for it), ⌘K switches
session, ⌘[ / ⌘] go to the previous / next one, ⌘N starts one. The message
field below the terminal still sends whole prompts through `/send`.

Tapping a link opens it: a localhost address in the preview, a sign-in page over
the app, anything else in Safari. Holding shows Copy Link, Paste and Select
Text, which puts the last 3,000 lines on a page to select from. The Mac marks
the rows that carry on in the next one, so a long link is one link.

### Signing in to a command-line tool

A login typed here finishes here (`Net/SignIn.swift`, `phone_login.odin`). A
tool that opens its page through `$BROWSER` (Claude Code) has it opened on this
iPhone when the terminal is on screen and was last typed into from here. For
one that only prints its link, **Sign in to <site>** appears above the keys.

The page uses Safari's cookies and passwords. If the tool waits on
`localhost:<port>` for the answer, the app listens on that port here while the
page is open and carries the answer to the Mac through the paired gateway. It
lets in only the address the link named. Tools that open the Mac's browser
themselves (npm, Wrangler) still do that too. A session on an SSH host can show
the page but not take the answer back.

### Signing agents in

**Usage and accounts** in the sidebar's settings lists the agents' accounts on
the Mac (`Odin/AccountsSection.swift`, `phone_accounts.odin`): which one is in
use, switch, sign in again, add, remove. A turn that is running finishes on the
account it started with. An older Mac shows usage only.

Signing in runs the agent's own login in a terminal on the Mac, shown in a sheet
(`Odin/AgentSignIn.swift`), so its page opens here as above. The terminal closes
once the login worked. When a chat stops because its agent is signed out, a card
above the message box offers to sign in and then to try the message again. The
app gets account names, never a login: codes and tokens stay on the Mac or pass
through memory.

Sessions are grouped by computer. On a narrow screen the list is a drawer
(left-edge swipe or the sidebar button); at 700 pt and wider it is a sidebar.

`-flingBenchmark` (with `-session <id>`) flings through the whole scrollback
and logs `DIRI_FRAME_PROBE` with frame intervals, dropped frames, main-thread
layout+draw time per frame and how many lines showed blank.

## Several computers

Pair more than one gateway (your Mac, `forge`) with **the gear → Connect a
Mac…**. Gateways are kept in Keychain in priority order (older builds'
single pairing is migrated on first launch). On launch, on returning to the
foreground, on every network change and every 15 s, all of them are probed
(`/api/health`, 3 s timeout) at once. The highest-priority reachable one is
*live* — shown in the toolbar and used for new sessions — and sessions from
every reachable gateway are listed together, tagged with the gateway's name.
Writes always go to the gateway that owns the session. **Prefer this
computer** moves a gateway to the top.

## Commands, skills and mentions

In a chat or a new one, "/" lists the commands and skills the agent can run and
":" lists the skills in the project and home folders, over the message field.
Choosing a command finishes its name; choosing a ":skill" puts its instructions
into the message. What starts a list, the order and what a choice replaces
follow the Mac's composer (`Chat/Completion.swift`, from `slash_menu.odin` and
`skill_expand.odin`). With a hardware keyboard, the arrows, Return, Tab and Esc
work the list. It needs a Mac that lists `skills` in `/api/health`; a chat on an
SSH host has none.

"@" lists the project's files and folders and, in a chat, the agents that can be
tagged. The Mac does the looking (`phone_mentions.odin`), by its own composer's
rules, and leaves out what git ignores. Choosing one finishes its name. A new
chat lists no agents, and a chat on an SSH host lists nothing else. It needs a
Mac that lists `mentions`.

## Scheduled

The alarm in the sidebar opens the Mac's scheduled tasks: when each runs next,
how its last run went, and its recent runs, whose sessions open from there. They
can be made, edited, paused, run now and deleted. The Mac writes the words for
its times (`diri-odin/src/phone_schedules.odin`), on its own clock; the phone
says which time zone that is when its own differs. The editor leaves out
arguments, the pre-run check and templates, which are set on the Mac. Only what
changed is sent, so they stay as they were, and so does a rule the editor can't
show. It needs a Mac that lists `schedules` in `/api/health`.

## New project

**New project…** in the folder menu of a new session makes an empty folder with
git set up, or clones an https, ssh or GitHub owner/name address with the Mac's
own git sign-in (`diri-odin/src/phone_new_project.odin`). The Mac does the work,
so it goes on when the page or the app closes. Projects are made on the paired
Mac, not on its SSH hosts. It needs a Mac that lists `newProject` in
`/api/health`.

## Quoting

Hold a paragraph, list item, code block or table of a reply to quote or copy
just that, or to quote the whole reply. Holding a reply's first line or a gap in
it is about all of it. Double-tap to select words, and choose **Quote** in the
edit menu. Only what the agent wrote can be quoted. Quotes wait above the
message being written, up to eight, and are kept with the draft. They are sent
as the Mac sends them (`Chat/Quotes.swift`, `composer_quotes.odin`): Markdown
blockquotes, led by `[1]`, `[2]` when there is more than one or there are
pictures.

## Comments on the changes

In a session's changes, tap a line to comment on it, and tap another to reach
from one to the other. ↑ and ↓ move the end touched last by a line, for a tap
that landed beside it. A comment is kept from its first letter. It waits in the
message box, as quotes do, and goes to the agent with the next message in the
Mac's form (`Chat/DiffComments.swift`, `diff_comments.odin`). Tap a waiting
comment to change it; ✕ removes it.

When the file changes, a comment goes along with its lines. One whose lines are
gone is listed above the changes and still sent, with the lines it was written
on. An agent in a terminal gets its comments pasted, so it needs a program that
takes pasted text. All of it needs a Mac that lists `diffComments`; shells and
SSH hosts have none.

## Side chats

A question about a chat that is not added to it, also while the agent works.
Hold a reply and choose **Ask in side chat** to ask with that reply quoted, or
send `/btw` and a question; `/btw` alone opens the side chat. It has its own
model and level, and later questions know the earlier ones. The Mac keeps it
(`diri-odin/src/phone_side.odin`), so an answer that comes while the phone is
away is there when it returns, and a question whose reply got lost is sent
again under the same id and asked once. Side chats asked on the Mac are the
Mac's own, and both end when Diri quits. Only chats the Mac can ask offer this:
Claude, on the Mac itself.

## Forking, retry and edit

While the agent isn't working, holding a message offers **Fork from here**: a
new chat with everything up to it. Forked from your own message, that message
waits in the new chat's field instead. **Fork** in the menu at the top of a chat
copies all of it. The fork is next to the chat it came from in the sidebar, as on the
Mac. **Retry** sends your message again and **Edit** replaces it; what came
after it goes, and stays recoverable on the Mac with ⌘⇧T. Files the agent
changed stay as they are: only the Mac can put those back.

## Dictation

The microphone in any message field turns speech into text: the words appear
in the field as they are recognised, ✓ keeps them and ✕ puts the message back
as it was. Nothing is sent or read aloud. Recognition runs on the phone
(`SpeechAnalyzer` on iOS 26+, otherwise `SFSpeechRecognizer` with
`requiresOnDeviceRecognition`). It stops, keeping the words, when the message
is sent, the screen closes, the app leaves the screen or a call comes in.

The simulator has no recogniser. DEBUG builds read `DIRI_VOICE_TEST_TRANSCRIPT`
(hear this text) and `DIRI_VOICE_TEST_AUDIO` (transcribe this file) from the
launch environment instead. `a|b|` hears `a`, then `b`, then nothing, one per
listen; `DIRI_VOICE_TEST_SPEECH_SECONDS` makes reading aloud a silent pause of
that length.

## Voice mode

The audio-lines button beside the microphone in a chat turns on hands-free
voice mode: it listens, sends what you said after a pause, stays quiet while
the agent works, reads a short version of the reply (its first paragraph,
without code), then listens again. Approvals and questions are read out and
answered by voice. Only a clear yes ("allow", "yes", "go ahead") allows; any
word of refusal denies; anything else is kept in the message field and asked
again. Voice mode never grants "always". The line beside the button says what
it is doing; a tap on it sends now, skips the reading, or resumes after a
pause, and so does a press on the headphones.

It is a state machine, `Voice/VoiceMode.swift`, copied from the Lean model in
`VoiceModel/`, where its properties are proved: the microphone and the speaker
are never on together, every finished utterance is sent once or kept, nothing
sends without words, turning it off always releases the audio, only the chat
it started in is read or answered, and approvals need a clear yes. Build the
proofs with `cd VoiceModel && lake build`. `VoiceModeTests` replays the same
scripts as `VoiceModel/Traces.lean` and checks the properties on random
traces. `Voice/VoiceDriver.swift` connects it to the microphone, the speaker,
the chat and iOS.

It needs a Mac with chats (`messages` in `/api/health`); elsewhere the button
is hidden. It keeps running with the screen locked (the audio background
mode), so the microphone indicator stays on while it is on.

While it is on, a Live Activity on the Lock Screen and in the Dynamic Island
says whether it is listening, sending, waiting for the agent, reading aloud or
paused, with buttons to pause or go on and to end it. It never shows what was
said or answered. The buttons are events the state machine already has
(`VoiceDriver.control`): a pause is a call's interruption, going on is its end.
Paused from there, it stays paused until someone says to go on. Before iOS 18
only an app in front may open the microphone, so there the button to go on
opens diri. The app renews the activity every minute while it runs; without
that for 150 seconds it reads "Voice mode ended". Nothing is pushed.

## Share sheet

diri is in other apps' share sheets for text, links, pictures and files. Choose
an open chat or a new one in a project, add a line, and send it or save it as a
draft. A new chat starts with the model, effort and permission last chosen on
the New page; the sheet names the model and the permission.

A share is written down before it is sent (`Shared/ShareItem.swift`, one folder
each in the App Group) and removed once the Mac has it. If the Mac doesn't
answer it stays, and the app sends it when it is next open
(`Outside/ShareInbox.swift`). The share sheet and the app may both try: they use
one message id, which the Mac delivers once (`sendOnce`), and a Mac without
that is not offered. If the Mac refuses it, or its chat was closed meanwhile,
it becomes a draft. A draft for a chat waits in that chat's message field.

Pictures are made at most 2000 pixels on the long side, one at a time and
without opening the full size, as an extension has about 120 MB. Other files go
up as they are, up to 12 MB each and ten at once, to a Mac that lists
`uploadFiles` in `/api/health`.

## Widgets

**Sessions** (Home Screen in three sizes, Lock Screen in three) shows what needs
you, failed, finished or is working, from every paired Mac; a tap opens the
session. **Usage** (small, medium and two on the Lock Screen) shows today's
spend, and the last days in medium; a tap opens the Usage page.

They ask the paired Macs themselves, over the same API as the app. iOS allows
some 40 to 70 refreshes a day, so Sessions asks for one every 20 minutes while
something is going on and every 40 otherwise, and Usage every hour and just
after midnight. The app also asks for one each time it leaves the screen. Each
answer is shown with its age from 30 minutes on (usage: 90). A Mac that stopped
answering keeps its last sessions for an hour, with their age, and then the
widget only says that it can't be reached. See `Shared/WidgetData.swift`.

`diri://session/<id>` opens a session, `diri://usage` the Usage page.

## Notes

A note is written on the phone first (`Notes/NoteStore.swift`, one file each in
Application Support) and matched with the Mac's whenever one answers: new notes
and edits are sent, the Mac's edits are read, and a note changed on both sides
asks which to keep. Notes open and save without a connection. Creating one on
the Mac needs a Diri that lists `notes` in `/api/health`; until then it stays
on the phone. Diri 1.0 makes its own empty notes, so there the Mac is needed.

## What the phone stores

Notes (one JSON file each) and the paired Macs (keychain) say which version of
their shape they are in `schemaVersion`; `Model/Stored.swift` has the rules for
changing one. Files from before versions are brought forward when they are
first read. A payload this build cannot read is kept as it was, in
`notes/unreadable/` or the `gateways.unreadable` keychain item, and the reason,
never the contents, goes to the log (`dev.dirijor.ios`, `storage`).

The app reads the paired Macs only from its own keychain item, which is where
every build has kept them. The widgets and the share sheet read a copy
(`Shared/SharedPairing.swift`) in the keychain group
`<team>.dev.dirijor.ios.shared`, written each time the app loads or changes the
list. So nobody pairs again after updating, and an older build put back on
finds its pairings. The tokens are in no file and no preference.

The App Group `group.dev.dirijor.ios` holds what was shared and not sent yet,
and `catalog.json`: the titles of the chats and folders last seen, so a share
can be addressed while no Mac answers.

## Pairing link

Settings › Phone access on the Mac shows the pairing code and link.

Paste that link into the app's first screen. It is split into a base URL and a
token, and the token is stored in the keychain — it is a bearer credential that
can start and kill processes on a real machine, so it does not go in
`UserDefaults`.

For the simulator, two launch arguments skip the setup screen:

```sh
xcrun simctl launch booted dev.dirijor.ios \
  -endpoint 'http://forge:7380/?token=…' \
  -session s_1ab7417f0c93          # optional: open straight into one session
```

## Fidelity to the desktop sidebar

The session list is meant to read as the same surface as diri's sidebar, so the
design tokens, the ordering model and the lineage rails were transcribed from
Diri 1.0's Rust (paths below are at the `v0.12.0` tag) rather than reinvented:

| Phone | Desktop |
| --- | --- |
| `Design/Tokens.swift` | `diri-ui/src/tokens.rs` |
| `Design/BrandMark.swift` | `diri-ui/src/brand.rs` |
| `Views/StatusGlyphView.swift` | `diri-ui/src/status.rs` |
| `Model/SidebarProjection.swift` | `diri-app/src/store/projection.rs` |
| `Views/SessionRowView.swift` | `diri-app/src/sidebar/view.rs` |

The agent marks parse the same 24×24 SVG path data the desktop parses, rather
than shipping rasterised copies that would silently go stale when the artwork
changes.

**Deliberate departures.** The desktop row is 28pt, which is a mouse target;
the phone row is 52pt with a 15pt title, read at arm's length. Rows are grouped
by computer rather than project (the branch is the second line). The glyphs,
colours and ordering are unchanged.

## What it does

- Sessions grouped by computer, then ordered exactly as the desktop orders them:
  pinned first, then manual rank, then arrival; siblings by creation time
  *ascending*.
- Spawn lineage drawn with the same rails — a full-height line while an ancestor
  still has siblings below, a half-height elbow on the column that parents the
  row, nothing where a rail would imply a relationship that is not there.
- Per-agent status marks tinted by attention: working in the agent's own colour,
  needs-input amber (red when the pending tool call is destructive), done-unseen
  green, idle and ended progressively dimmer.
- Tap a session for its live terminal, typed into directly, plus a message
  field for whole prompts.
- Swipe to mark seen or kill; long-press for the same actions plus fold.
- Pull to refresh, with an SSE stream for liveness and a 15s polling backstop
  for when that stream dies quietly.

## Not built yet

- **Push notifications when a session needs input.** The highest-value missing
  piece: today you have to open the app to discover that something is waiting.
- **Mouse reporting in the terminal.** Taps open links and focus the keyboard;
  they are not sent to programs that asked for the mouse.
- **Archived bucket, rename, drag-to-reorder.** The projection already computes
  the archived list and honours a manual order; no UI reaches them.

## Distribution

See [TESTFLIGHT.md](TESTFLIGHT.md) for owner setup, signing, privacy/review
notes, upload steps, and the physical-device checklist. Simulator signing is
off; device builds use automatic signing with your explicit development team.

```sh
bash scripts/testflight.sh check
DIRI_APPLE_TEAM_ID=YOURTEAMID DIRI_BUILD_NUMBER=2 \
  bash scripts/testflight.sh archive
```

The scripts never upload, invite testers, or overwrite an existing archive.
The app icon is the Mac app's, `../diri-odin/assets/diri.icon`; Xcode compiles it
into every size and into the Dark, Clear and Tinted styles.
A successful unsigned build is not proof of signing, TestFlight acceptance,
camera permission behavior, or real cellular/Tailscale connectivity.

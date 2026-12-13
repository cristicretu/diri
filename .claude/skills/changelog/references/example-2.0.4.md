# Worked example: Diri 2.0.4

2.0.4 shipped commits `bf65902d3..000aa17f0`. It was also the first Linux and Windows release since 2.0.2, because 2.0.3 (`bc50ee285..bf65902d3`) went out for Mac only (`gh release view odin-v2.0.3 --json assets` lists only Mac files). So the notes cover two audiences: Mac users, who get 2.0.4's own changes, and Linux and Windows users, who also get all of 2.0.3.

## Before: what was published

```markdown
- Fixed: a Claude started from a fish shell flickered between working and finished in the sidebar and kept sending "Finished" notifications.
- A session that finishes again right after a moment's work no longer notifies twice.
- Each state has its own edge in the sidebar and on the canvas: needs you breathes, done shows one sweep and then a still ring, working moves.
- Follow-up messages move from the composer into their bubble.
- On a Force Touch trackpad, settling a row, dropping a file on a pane and sending from the home end in a light tap.
- Computer use: Apple's Device Hub and a connected iPhone, Google Sheets, checklists and data grids work better.
- Linux and Windows get everything from 2.0.3, including the session canvas and the new model picker.

Windows builds aren't code-signed yet, so SmartScreen warns before the first launch.
```

What's wrong with it:

- **No order of importance.** A bug fix leads, the visible new feature is third, and a whole release's worth of Linux and Windows changes is squeezed into the last bullet.
- **Fixes are mixed with features.** Some start with "Fixed:", others ("no longer notifies twice") don't.
- **Internal words.** "needs you breathes, done shows one sweep", "the home", "composer", "Computer use: Apple's Device Hub and a connected iPhone, … work better".
- **Garbled grammar.** "settling a row, dropping a file on a pane and sending from the home end in a light tap."
- **No pictures**, for a release whose main change is visual.

## Choices made

| PR | Decision | Why |
|---|---|---|
| #1196 state edges | Lead, with the canvas GIF from the PR | First thing anyone sees after updating; motion is the point, so a loop, not a still |
| #1177 canvas, #1187 picker, #1190, #1170, #1180, #1184 | "New on Linux and Windows" | 2.0.3 was Mac only; the canvas gets the section's one picture, the rest are one line each |
| #1185 settle crumble, #1174 home send | Left out of the Linux/Windows list | The PRs say Linux and Windows keep the old move (no new shader there) |
| #1197 follow-up move, #1195 haptics, #1193/#1191 computer use | Other changes, one line each | Small; haptics is scoped "On a Mac with a Force Touch trackpad" |
| #1194 fish flapping | Fixes, symptom first | The user saw flicker and repeated notifications; that's the line |
| #1192 CI, #1198 README, #1178 build numbers, #1181 ImgBot, #1179/#1186 iPhone | Left out | Not noticeable in the desktop app; iPhone ships through TestFlight |

Pictures: both from the merged PRs, looked at full size and as GIF contact sheets. The canvas GIF is the PR's committed file at the merge commit (raw URL). The full-window canvas still is the PR's attachment URL. The PR's `canvas-dark.png` was rejected because its sidebar shows a fixture age of "2971w".

## After

```markdown
### See which agents are done, waiting or working

Each session's edge now shows its state, in the sidebar and on the canvas. A session waiting for you breathes amber. One that just finished gets a sweep of light, then keeps a still green ring until you open it. A working one has dots moving around its edge.

![Sessions as tiles on the canvas. Working ones have dotted edges with moving dots, ones waiting for an answer glow amber, finished ones keep a green ring, and a session finishes partway through.](https://raw.githubusercontent.com/cristicretu/diri/6e297d391dc7d068d3cad0b058ca8613d2c9eb2d/diri-odin/docs/assets/state-edges/canvas-states.gif)

### New on Linux and Windows

Everything from 2.0.3, which came out for Mac only.

**Every session on one canvas.** Press Ctrl+Alt+0 to see all your sessions as tiles, grouped by project.

![Seven projects, each a cluster of session tiles with its name above it. The tiles waiting for an answer are outlined in amber.](https://github.com/user-attachments/assets/7f71ebc8-f711-4757-bc77-7aba0c8756fa)

- The model picker is one list you can search (`op55` finds Opus 5.5), with an Intelligence slider for how hard the model thinks.
- The model picker offers to update Codex when a newer one is out, so new GPT models show up.
- Code Mode for Claude chats, set before the first message: Claude runs several tools in one step.
- An orchestrator waiting on a child session answers you right away.
- Codex chats start again when a shared MCP server has the same name as one in Codex's config.

### Other changes

- A message you send moves from the message box up into its bubble.
- On a Mac with a Force Touch trackpad, you feel a light tap when a settled row lands, a dropped file lands, or a prompt sent from the new-session screen comes to rest.
- Computer use can work an iPhone through Apple's Device Hub, and is better at Google Sheets, checklists and data grids.

### Fixes

- An idle Claude started from fish no longer flickers between working and finished, or sends "Finished" notifications over and over.
- A session that finishes, works for a moment and finishes again no longer notifies twice.

Windows builds aren't code-signed yet, so SmartScreen warns before the first launch.
```

## Website entry cut from it

```json
{
  "version": "2.0.4",
  "date": "December 13, 2026",
  "headline": "See which agents are done, waiting or working",
  "summary": "Diri 2.0.4 shows each session's state on its edge, brings the session canvas and the searchable model picker to Linux and Windows, and stops an idle Claude started from fish from notifying over and over.",
  "items": [
    {
      "title": "See which agents are done, waiting or working",
      "text": "A session waiting for you breathes amber, one that just finished keeps a still green ring until you open it, and a working one has dots moving around its edge.",
      "clip": "/assets/whats-new/state-edges.webp",
      "width": 800,
      "height": 550,
      "alt": "Sessions as tiles on the canvas. Working ones have dotted edges with moving dots, ones waiting for an answer glow amber, finished ones keep a green ring, and a session finishes partway through."
    },
    {
      "title": "Every session on one canvas, now on Linux and Windows",
      "text": "Press Ctrl+Alt+0 to see all your sessions as tiles, grouped by project, and click one to open it."
    },
    {
      "title": "A model picker you can search, now on Linux and Windows",
      "text": "One list for every model: op55 finds Opus 5.5, and the Intelligence slider sets how hard the model thinks."
    },
    {
      "title": "Fewer false alerts",
      "text": "An idle Claude started from fish no longer flickers between working and finished or sends Finished notifications over and over."
    }
  ]
}
```

The clip is `state-edges.webp` (800 × 550, 100 frames at 20 fps, 436 KB), made with:

```sh
ffmpeg -i canvas-states.gif -vf fps=20 frames/f%03d.png
img2webp -loop 0 -d 50 -lossy -q 60 -m 6 frames/f*.png -o state-edges.webp
```

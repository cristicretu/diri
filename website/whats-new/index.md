# What’s new in Diri

> Diri 2.0 adds chats beside your terminals, a new iPhone app and more. See every release.

## [Diri 2.0.18](https://diri.sh/whats-new/2.0.18.md) (December 23, 2026)

Diri 2.0.18 imports T3 Code chats, adds Codex Auto's reviewer, signs Windows builds via SignPath, and shrinks updates to 2 MB diffs.

- **Import T3 Code chats**: Your T3 Code chats open in Diri in their projects and worktrees. If an agent is mid-turn in T3 Code, Diri waits for that turn to finish before continuing.
- **Codex Auto reviewer**: In Auto, Codex edits files in the project on its own and sends actions outside the project or on the network through Codex's reviewer first, bringing blocked requests to you.
- **Signed Windows installers**: Windows installers are now code-signed through SignPath Foundation.
- **2 MB delta updates and inline media**: Updates download roughly 2 MB diffs instead of the full app, videos play inside replies, and Claude chats gain native forks and /btw side chats.

## [Diri 2.0.15](https://diri.sh/whats-new/2.0.15.md) (December 20, 2026)

Diri 2.0.15 adds Windows PCs as remote SSH hosts, imports Rex sessions alongside herdr, and keeps 500 sessions and long histories responsive.

- **Windows PCs as remote hosts**: Add a Windows PC over SSH, wake it from Diri, and run remote sessions there alongside Mac and Linux hosts.
- **Import Rex and herdr sessions**: Bring your existing Rex and herdr sessions straight into Diri alongside Claude Code and Codex history.
- **Built for hundreds of chats**: Long histories open right away, queued messages survive dropped connections, and the background daemon rests when agents are quiet.

## [Diri 2.0.11](https://diri.sh/whats-new/2.0.11.md) (December 17, 2026)

Diri 2.0.11 resumes interrupted agent turns after crashes or updates, adds a native Phone pane, and renders single-pass Metal Liquid Glass.

- **Auto-resume interrupted turns**: If an agent crashes or is killed mid-turn, or Diri restarts for an update, the turn resumes on its own.
- **Native Phone pane**: Keep iOS Simulator or iPhone Mirroring open in a native pane beside your chat, ready for computer use.
- **Single-pass Metal Liquid Glass**: Translucent chrome renders in a single Metal pass with adaptive contrast and a smooth top header blur.

## [Diri 2.0.9](https://diri.sh/whats-new/2.0.9.md) (December 16, 2026)

Diri 2.0.9 adds rich approval cards with inline diffs and code previews, code font and editor settings, and faster long chats.

- **Rich approval cards**: Permission prompts show inline diffs and code previews above the message box, with a clear audit trail for denied requests.
- **Code font and editor settings**: Pick your preferred external editor, code font, and chat text size in Settings.
- **Faster long replies**: Opening and scrolling 2,000-line replies stays locked at 120 frames a second.

## [Diri 2.0.7](https://diri.sh/whats-new/2.0.7.md) (December 14, 2026)

Diri 2.0.7 adds custom terminal fonts, a pinch-out session canvas, and cuts resting memory to 114 MB GUI with 0.14% idle CPU.

- **Custom terminal fonts**: Choose any installed font and size for your terminals in Settings.
- **Every session on one canvas**: Pinch out, or press ⌥⌘-, to zoom out to a live canvas of every chat and terminal grouped by project.
- **Leaner at rest**: Measured on an M4 Max: 114.5 MB GUI at rest (138.0 MB with daemon), 0.73 MB per extra thread, and 0.144% idle CPU.

## [Diri 2.0.0](https://diri.sh/whats-new/2.0.0.md) (December 11, 2026)

Diri 2.0.0 is a native Odin and Metal rewrite that opens in 80 ms, adds chats beside real terminals, and ships for Mac, Linux and Windows.

- **Native Odin and Metal rewrite**: Opens in 80 ms, opens a chat in 32 ms, puts a key on screen in 25 ms, and scrolls at 120 frames a second.
- **Chats and real terminals side by side**: Switch between native chat views and full CLI terminals, tag @Codex in a Claude chat, and quit or update without stopping running agents.
- **Mac, Linux and Windows**: Ships for macOS 14+, Linux (AppImage, .deb and Nix flake), and Windows, alongside the companion iPhone app.

## [Diri 0.11.6](https://diri.sh/whats-new/0.11.6.md) (November 19, 2026)

Diri 0.11.6 lets an agent learn a task in a Mac app and repeat it, keeps pinned projects in the sidebar, and asks and interrupts less.

- **App Skills**: An agent does a task in a Mac app once and saves it. Later runs repeat it without a model, with new values or over a list.
- **Pinned projects stay put**: A pinned project keeps its place in the sidebar after its last session closes.
- **Fewer interruptions**: Closing a session no longer asks first, and messages that only confirmed what you just did are gone.
- **Skill usage**: Settings > Skills shows how often each skill runs, and which ones you never use.

## [Diri 0.11.5](https://diri.sh/whats-new/0.11.5.md) (November 9, 2026)

Diri 0.11.5 draws Mermaid diagrams in notes, lets you drag sessions between projects, keeps your selected row visible when you fold, and makes remote sessions sturdier.

- **Mermaid diagrams in notes**: Write a ```mermaid block and the note draws the diagram.
- **Drag sessions anywhere**: Drag a session and the rows make room as you go. Drop it on another project to move it there; the list scrolls when you drag near its edge.
- **Folding keeps your place**: Folding a session or project no longer hides the row you're working in. It stays visible until you select something else, and ⌘J or Quick Open no longer unfolds things for good.
- **A better Links popover**: Filter links by kind, read pull request states at a glance, and press Esc to close the popover without interrupting the agent.
- **Sturdier remote sessions**: Remote agents survive large pastes, recoverable Holder errors, and a full disk or file-descriptor limit on the host.
- **And more**: IME input composes at the cursor, notes open on your iPhone, a corrupt prefs.json no longer stops launch, and idle-hiding keeps sessions with a running background shell.

## [Diri 0.11.1](https://diri.sh/whats-new/0.11.1.md) (November 2, 2026)

Diri 0.11.1 adds a launch ring on a held ⌘T, find in notes, smoother note scrolling, and safer computer use for agents working side by side.

- **Hold ⌘T for anything new**: Hold ⌘T and a ring opens under the pointer: flick toward an agent, Terminal or Note and let go. A tap still starts your default agent, and holding the keys never starts more than one.
- **Talk with your agent**: When an agent finishes, Diri reads what matters aloud. Answer out loud and end with “send to agent”. Everything stays on this Mac.
- **Agents use your Mac, side by side**: Agents open apps in the background, each with its own cursor, and ten can work at once without touching your mouse or keyboard. Computer use now waits for controls to be ready and checks each action landed.
- **Find in a note**: ⌘F searches the open note, every match highlighted. ⌘B makes text bold.
- **Smoother notes**: Notes scroll smoothly, wide tables scroll sideways on their own, and the line you're reading holds still.

## [Diri 0.11.0](https://diri.sh/whats-new/0.11.0.md) (October 30, 2026)

Diri 0.11.0 adds Lua scripting, readable splits and terminal setup import, keeps every byte of a flood, and runs on a faster terminal core.

- **Script Diri with Lua**: An init.lua in ~/.config/diri adds keys, key modes, palette commands and event handlers, and reloads when you save. dirijor script runs one-off scripts.
- **Splits you can read at a glance**: A split tab draws its layout in the sidebar and tab strip, each pane colored by what it's doing. Drag panes by their title to rearrange them.
- **See the question, keep the title**: A waiting session keeps its name and shows its question on a second line.
- **Bring your terminal setup**: Import font, theme and cursor from Ghostty, iTerm2, WezTerm, kitty, Alacritty or Terminal, with every change shown first.
- **Nothing lost, less waiting**: Floods of output arrive complete, idle tabs cost nothing, Find searches all of history, and resizing keeps every line.
- **A faster terminal core**: Diri's terminal engine is rewritten and processes terminal text 3–4× faster.

## [Diri 0.10.0](https://diri.sh/whats-new/0.10.0.md) (October 18, 2026)

Diri 0.10.0 reads finished turns aloud, lets agents use Mac apps in the background, prices new models from LiteLLM, and moves to AGPL-3.0.

- **Talk with your agent**: When an agent finishes, Diri reads a short summary aloud. Answer by voice and end with "send to agent".
- **Agents can use your Mac's apps**: A background computer tool drives real Mac apps while your cursor, keyboard, and focus stay yours.
- **Model prices stay current**: Claude and Codex cost estimates use rates fetched from LiteLLM when the release is built, including new model ids such as gpt-6.1-sol.
- **AGPL-3.0**: Diri stays free, including for commercial use. If you distribute a modified copy, or let people use one over a network, you must offer them its source under the same license.

## [Diri 0.9.0](https://diri.sh/whats-new/0.9.0.md) (October 1, 2026)

Diri 0.9.0 adds Notes: plans and to-do lists that sit next to your agents, where any to-do can start an agent with the note as its brief.

- **Notes**: Think next to your agents. Type / for blocks and @ to link a session; every note is plain Markdown on disk.
- **To-dos that start agents**: Press ⌃⌘↩ on a to-do to hand it to an agent with the note as context. Its progress shows up right under the to-do.
- **Search every note**: ⇧⌘F finds a note by anything it says, not just its title.

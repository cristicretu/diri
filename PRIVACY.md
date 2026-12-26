# Privacy

Diri has no account system or advertising. It records diagnostics (crashes,
hangs, errors and timings) so bugs can be fixed from a report instead of a
reproduction, and shares them with the project unless you turn that off. The
project does not run a service that receives your terminal contents or session
history.

## Diagnostics

Every Diri process (the app, its Engine, and each session's Holder) keeps a
flight recorder: a local log of what it did, in
`~/Library/Application Support/Dirijor/telemetry/spool`, capped at 64 MiB.

**What is recorded:** app, macOS and CPU versions; crashes with their stack
frames; hangs and slow frames; memory, CPU and open-file counts; how long
sessions take to start, attach and first draw; errors and their codes;
whether copy, paste, file drops and updates worked (with size classes such as
"under 1 KB", never contents); which commands ran (by name); once-only setup
milestones (first launch, first agent ready and whether it was installed from
the welcome, first and second agent session, first agent started by another
agent, a launch on a later day) with the time since first launch; and identifiers
that let a report be followed: session ids, agent names, and agent
conversation ids. Folders are recorded only as a one-way hash. Errors are
recorded as codes and classes. Free-form error messages,
subprocess stderr and panic payloads are excluded; stack symbols and source
locations remain available for diagnosing crashes.

**What is never recorded:** terminal output or input, prompts, pasted or copied
text, file contents, environment variables, command lines, URLs you open,
passwords or keys.

**Where it goes:** unless you turn sharing off, the Engine uploads the log
about once an hour (within a minute after a crash or other incident) to a
Cloudflare Worker operated by the project. Uploads carry a random install id,
the short Support ID derived from it, and the name you chose (your macOS login
name unless you change or clear it). They are kept for 30 days and then
deleted; only the maintainers can read them.

**Your controls:** Settings › General › Privacy has the switch (*Share
diagnostics to help fix bugs*), the name, your Support ID, *Send now* and a
button that shows the local folder. Turning sharing off stops uploads at the
next cycle; recording stays local. Missing, unreadable or malformed settings
disable uploads. A settings change only appears saved after it has been
written successfully. *Send now* uploads what has been recorded so far
immediately, even with sharing off: clicking it is a one-time choice to send.
Setting `DIRI_TELEMETRY=off` in Diri's environment turns recording off
entirely. Help › Report a Problem… marks the moment in the log, sends it right
away the same way, copies your Support ID and opens a GitHub issue with it
filled in.

## Diri Odin usage counts

Diri Odin (the app in `diri-odin/`) does not keep the flight recorder above. It
sends only usage counts, to the same Cloudflare Worker, so the project knows how
many people use it and how much:

**What is sent:** an install id and the Support ID derived from it (Diri
1.0's install id if 1.0 was used on this Mac, otherwise a random id generated
once, not derived from the Mac's hardware); no OS login username (a name is
sent only if you explicitly set `DIRI_NAME` in the environment or saved a
custom name in Diri 1.0's diagnostics settings; otherwise the field is
omitted); the app version and build,
macOS version and CPU architecture; each day the app was opened and how many
times; how many sessions were started, by kind (chat or terminal) and agent
(for example Claude Code, Codex, a plain shell), each with a fresh random id
that is linked to nothing on your Mac; and the same once-only milestones as
above (first launch, first and second agent session, a launch on a later day).

**What is never sent:** OS login usernames (unless explicitly opted in as above),
prompts, replies, terminal output, code, file names or
paths, project or repository names, host names, or anything you type. The Worker uses your IP address only for rate limiting and does not
store it.

**When:** at most one upload a day (the first one shortly after the first
launch), retried every few hours if the service is unreachable. Uploads run in
the background and never wait on the interface. Counts waiting to be sent are
kept in `~/.diri-odin/analytics.json`.

**Your controls:** Settings › General › *Share usage and crash reports* (on by default).
Turning it off stops sending and discards counts not yet sent. Setting
`DO_NOT_TRACK=1` or `DIRI_TELEMETRY=0` in Diri Odin's environment turns it off
entirely. Development builds send nothing unless `DIRI_TELEMETRY=1` is set.

## Data stored on your Mac

Diri stores session state, terminal replay logs, host configuration, preferences,
usage summaries, and search/index data under these locations:

- `~/Library/Application Support/Dirijor` (including the diagnostics log under
  `telemetry/`)
- `~/Library/Application Support/diri`
- `~/Library/Caches/diri/updates`
- `~/.diri-odin` (Diri Odin)

Terminal logs can contain prompts, command output, repository paths, and secrets
printed by a process. Treat them as sensitive. Before attaching diagnostics to
an issue, review and redact them. Archiving can intentionally preserve session
metadata. Deleting the directories above removes all Diri-managed local data
after Diri and its daemon are stopped.

## Network activity

Diri connects to GitHub Releases to check for and download updates, and to the
project's diagnostics service unless you turn sharing off (see above). When a
note shows a picture linked by web address, Diri downloads that picture from
its address once and keeps it in a local cache; the request carries no cookies
or credentials, and the address is not recorded in diagnostics. It may also
make network connections when you explicitly use remote hosts, PR monitoring,
browser automation, or a tool/agent that uses the network. Those tools and
services have their own privacy practices. Diri does not proxy their traffic
through a Diri-operated server.

Remote-node credentials remain in the mechanisms you configure (for example,
SSH configuration and your keychain); they are not sent to the Diri project.

## Process access

Diri is not sandboxed because its core function is to launch shells and coding
agents, create worktrees, and communicate with local tools. Child processes run
with your macOS user privileges and may inherit environment variables. Only run
agents and MCP servers you trust, and review their permissions separately.

For vulnerability reports, follow [SECURITY.md](SECURITY.md).

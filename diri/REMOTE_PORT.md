# Remote Architecture: Bootstrapped PTY Holders

## Status

The remote transport refactor is complete.

As of 2026-08-09, the bootstrapped Rust Remote PTY Holder is Diri's only remote
session transport. The former Rust `ssh -t` + `tmux` implementation, its session
naming, cleanup paths, configuration surface, tests, and runtime fallback have
been removed. Diri never falls back to `tmux`.

This document is the active architecture and maintenance baseline, not an
initial proposal or migration plan. In this document:

- **completed baseline** means the Rust-only bootstrap and PTY replacement that
  define the current remote architecture;
- **future enhancement** means optional functionality that may be built on top
  of that architecture and does not make the remote refactor incomplete;
- **Remote Helper** and **`diri-remote`** refer to the same minimal executable;
- **Holder** means the per-session process that owns the remote PTY and Agent
  process tree.

The completed execution path is:

```text
Diri desktop app
  -> local Rust Engine
  -> ssh -T binary channel
  -> short-lived remote Bridge
  -> per-session diri-remote Holder
  -> Claude Code / Codex / Shell
```

The removed path was:

```text
Diri
  -> local PTY
  -> ssh -t
  -> remote SSH PTY
  -> remote tmux PTY
  -> Agent
```

## Design priorities and hard constraints

The priority order is fixed:

1. correctness and stability;
2. performance among correct designs;
3. least privilege and the smallest remote dependency surface;
4. explicit recovery and diagnostic behavior.

Correctness is a release gate. Session identity, input delivery, PTY draining,
terminal reconstruction, process cleanup, and authentication boundaries must
not be weakened for throughput.

The implementation is entirely Rust-owned under this workspace. For remote
architecture and maintenance decisions, `Sources/`, `Package.swift`, Swift
tests, Swift daemons, Swift Holders, and Swift wire formats are treated as
nonexistent. Historical Swift behavior does not create a compatibility
requirement.

The current baseline:

- uses SSH only as an authenticated, encrypted byte transport;
- translates local process-control signals to the verified Helper target OS before sending the existing numeric signal frames;
- gives Diri direct ownership of the remote Agent PTY lifecycle;
- requires no remote `tmux`, `screen`, `zellij`, Node.js, Python, `socat`, `nc`,
  `curl`, `wget`, or preinstalled Diri service;
- never requests `sudo` or host-wide configuration;
- fails closed with a structured error when no valid Helper artifact or
  capability-compatible Helper is available;
- retains orchestration and user-facing state in the local Rust Engine.

## Local Engine event cursor identity

The local control Hello includes additive `engineInstanceId`, a random identity
created once with the Engine's control server and event bus. Build IDs and PIDs
are not event cursor identities. The client retains an event replay cursor only
across connections that verify the same Engine instance. A changed instance
resets the cursor before subscribing; older Engines without this field receive
subscriptions without a replay cursor. A conflicting Hello on one connection
fails closed and reconnects. Connection generations reject messages and delayed
handshake/subscription completions from old sockets.

This scopes local event replay only. It does not make event history durable,
recover dropped application state, or alter Remote Holder controller epochs,
transport, or PTY ownership.

## Terminal input-mode projection

Protocol minor 9 adds optional `terminal-input-modes-v1`. A capable Holder
publishes a bounded `InputModes` record immediately before the snapshot/delta
with the same sequence, admitting both frames as one queue transaction. The
Engine commits modes only after validating that grid; a new Hello clears the
pending projection. Mode-only changes use the same publication path. Older
controllers receive neither the capability nor new messages, and old Holders
remain usable with unknown input-mode state. Mode-dependent automated key
requests fail explicitly when that state is unavailable. Desktop arrows and
Home/End retain their historical normal-cursor CSI encoding for these legacy
sessions instead of disabling navigation after an upgrade. This compatibility
choice does not claim or persist known modes; observed application-cursor modes
always override it. Keypad keys type their characters in every legacy mode
(DECKPAM is observed but, as on a Num Lock keypad, changes no bytes), so they
need no observed modes; kitty-flag programs get keypad key codes. Controller and
enhanced-keyboard admission checks remain enforced by the Engine.

Local app/client `Modes` frames retain their existing first byte and gain an
optional versioned tail. GUI and CLI share one pure key encoder; there is no new
Holder attachment or terminal owner. Local restart checkpoints carry optional
versioned keyboard state. Missing state and truncated replay are unknown, not
an observed default. See [terminal key input](docs/terminal-key-input.md).

## Account-profile enhancement

The local Engine owns the account-profile catalog and durable per-session
launch binding described in [ACCOUNTS.md](ACCOUNTS.md). A remote profile is scoped
to one Agent and saved host. Its directory resolves against the remote login
environment; credentials never move between machines. The Engine prepares a
missing provider directory with its existing bounded, authenticated fixed-script
SSH seam (the directory travels as stdin data), then sends the selected provider
environment through the existing structured LaunchRequest. Resume and fork use
the recorded binding, not the current catalog default. Cross-host migration of
bound sessions fails until an explicit destination-account mapping exists.

An explicit same-host Claude account continuation is also owned by the local
Engine. It preflights the source and destination, stops the existing Holder's
Agent tree, reads the final main JSONL transcript through bounded fixed-script
SSH, installs it atomically in the selected profile, and resumes the same
conversation through the existing Holder launch path. Only transcript bytes
travel through Engine memory; credentials and provider configuration never move.
The transcript is bounded to 64 MiB. Symlinks and conflicting destination history
fail closed; an existing byte-prefix copy permits switching back. The updated
profile binding is durable before relaunch. Preflight errors leave the original
session running; later failures keep the saved conversation recoverable and
report the stopped session. This does not implement cross-host handoff, file
rewind/subagent checkpoint transfer, or provider usage/authentication discovery.

The Helper protocol and Holder ownership remain unchanged. Account settings,
directory preparation, and profile resolution belong to the local Engine;
the Holder receives only the resulting argv/environment/cwd. This enhancement
adds no remote service, credential store, or transport dependency.

Local Codex account switching is a separate local Engine enhancement. It stores
file-backed provider logins in owner-only slots beside the local account catalog,
replaces only the shared `~/.codex/auth.json`, and resumes the same native IDs in
open local Diri tabs. It never copies transcripts, MCP settings, plugins or tool
credentials. Hosted connectors such as Slack still require authorization for the
selected provider account. This does not alter remote launch, Helper ownership,
SSH or the remote protocol. See [ACCOUNTS.md](ACCOUNTS.md) for limitations.

## Remote transcript usage enhancement

The Usage page collects available Claude Code and Codex transcript usage from
configured SSH hosts, including conversations started outside Diri. The local
Engine owns host selection and collection requests. A short-lived `usage`
Helper command scans provider transcript directories with the same Rust parser
used locally and returns bounded daily/model token aggregates. It never sends
prompts, transcript text, credentials, or full environments to the app. The shared
Rust usage crate applies the same bundled estimate rates locally and remotely;
the app owns aggregation and display. No usage work runs inside a Holder.

Protocol 1.7 adds the management capability (`transcript-usage`), independent of
live session protocol handshakes. Each request uses the exact verified packaged
Helper through `ssh -T`; older live Holders retain their Build ID and continue
running. Collection adds no daemon, watcher, service, package, or node requirement.

Requests and output are bounded. Local and remote snapshots are replaced per
host rather than repeatedly added. Failed refreshes retain the last successful
host snapshot and expose its stale status; never-collected hosts are shown as
unavailable. Removed hosts stop contributing. Local collection does not wait
for SSH. Remote collection is paced independently of local transcript writes:
two hosts at a time, with a 45-second scan RPC timeout after bounded
bootstrap. Hosts are polled only while the Usage page is on screen: when it
opens with data older than five minutes, then every five minutes while it
stays open; a closed page issues no SSH command. Background SSH requires `BatchMode=yes` and strict host-key checking;
users authenticate through existing Remote settings. The Helper reuses the
shared incremental ledger in an owner-only `usage-v1` directory under its state
root. A stable random usage-store identity deduplicates SSH aliases. The app
persists the latest aggregate per configured destination for offline display.

A poll of a host whose current Helper target is already known costs one SSH
command: the fixed channel script runs the exact Build ID's `probe` (stdin
closed) and, only when it exits successfully, `exec`s `usage` in the same
channel. The Engine verifies the probe line exactly as the separate probe path
does before accepting the response; a missing, failed or mismatched probe
forgets the cached target and takes the full verified bootstrap path. Only
read-only management commands may share a probe channel. The Helper keeps the
login-environment values that select roots (`HOME`, `CLAUDE_CONFIG_DIR`,
`CODEX_HOME`, never the full environment) in an owner-only
`usage-v1/login-environment.json`, reused while the account shell, HOME, the
stat stamps of the standard shell startup files and a one-hour age all still
match; otherwise the two login-shell captures run again.

A scan permits at most 100,000 filesystem entries, depth 48, 256 MiB of changed
bytes per file and 1 GiB of changed bytes in total; preflight is bounded to 20
seconds. Responses contain at most 4,096 daily/model buckets and 2 MiB. Exceeding
a bound fails the refresh, preserving the prior visible summary. The parser reads
provider JSONL transcripts locally on the remote host and exports only usage
aggregates; credential files are not read.

`diri-usage` now owns the existing local transcript parser, incremental ledger,
and projections. Reusing the existing serde, serde_json, libc and diri-proto
dependencies avoids a second accounting implementation. Unchanged-file tests
require zero parsed transcript bytes on a warm refresh.

The initial scope is the remote login account's standard provider directories
and login environment overrides, plus saved Diri account profiles for that host.
Profile directories travel as validated JSON data over stdin. Arbitrary directories
and accounts belonging to other operating-system users are not searched. Token counts reflect available
transcripts; estimated API cost is not a subscription bill. Subscription quota
windows remain a separate local-account feature.

Acceptance covers fixture transcripts for both providers, incremental refresh
and repeat-request deduplication, bounded and malformed responses, unavailable
hosts with retained history, and the Engine-only SSH route. Remote usage does
not change PTY ownership, session identity, input, output, or Holder lifecycle.

## Why the old transport was replaced

`tmux` provided a practical PTY, process survival, and reconnection mechanism,
but it also imposed a remote package dependency and inserted another terminal
emulation layer:

```text
local PTY -> SSH PTY -> tmux pane PTY -> Agent
```

Each layer could alter `$TERM`, color handling, mouse events, resize behavior,
alternate-screen behavior, control sequences, and TUI layout. The local Engine
also owned only the local `ssh` process, which prevented precise observation and
control of the remote foreground process group, child processes, signals,
resource facts, and exit causes.

Diri already uses Holder processes to decouple PTY, Agent, GUI, and daemon
lifecycles locally. Applying the same ownership model remotely removes the
external multiplexer while keeping SSH-only onboarding.

## Component and authority model

### Local Rust Engine

The local Engine is authoritative for:

- `SessionRecord` and project/worktree identity;
- Agent manifests and structured launch requests;
- status reduction, including Working, Permission, Question, and Done;
- desktop broadcasts and user-visible lifecycle operations;
- host configuration and remote bootstrap orchestration;
- reconnect policy and remote failure classification;
- local-to-remote version and capability gates.

The desktop app and `diri-client` request remote operations through the Engine.
They do not execute SSH directly.

### Remote Helper

`diri-remote` is deliberately not a second Diri Engine. It owns only facts that
cannot remain local:

- one Agent PTY and process tree per session;
- the current terminal grid, cursor, modes, and dimensions;
- bounded raw output and bounded scrollback;
- the pixels of inline images placed on that grid, in a bounded memory store
  (`inline-images-v1`, see "Inline images");
- output sequence and offset;
- process exit facts;
- one controller lease and its monotonically increasing epoch;
- one owner-only Unix domain socket for attachment.

The Helper exposes these subcommands:

```text
diri-remote probe
diri-remote launch
diri-remote attach
diri-remote inspect
diri-remote list
diri-remote kill
diri-remote environment
diri-remote directories
diri-remote list-dir
diri-remote usage
diri-remote persistence
diri-remote gc
```

Each session has exactly one independent Holder and one Unix socket. There is no
multi-session remote Diri supervisor. A Holder may spawn one minimal liveness
guard whose only responsibility is to wait for Holder pipe closure and kill
that session's Agent process group. The guard owns no PTY, socket, terminal
state, or orchestration.

### Shared Rust crates

The completed ownership boundaries are:

- `diri-engine`: local session authority, host orchestration, bootstrap, SSH,
  reconnect, and status reduction;
- `diri-proto::remote_pty`: versioned Helper protocol and wire codec;
- `diri-pty`: shared low-level PTY primitives and bounded metadata checkpoint scheduling;
- `diri-terminal-state`: shared headless parser, grid, snapshot, and diff model;
- `diri-remote`: minimal remote Helper executable;
- `diri-client`: app-to-Engine client only;
- `diri-term`: GPUI terminal rendering and input integration;
- `diri-app`: desktop UI and user actions;
- `diri-node`: optional enhanced node mode, never required by SSH bootstrap.

`diri-remote` does not depend on GPUI, `diri-app`, `diri-client`, `diri-node`, or
the full Engine. There is one shared terminal parser implementation rather than
separate local and remote parsers.

## SSH transport

Helper protocol channels use:

```bash
ssh -T
```

SSH performs authentication, encryption, remote command execution, and binary
byte transport. It does not allocate or own the Agent PTY. Helper frames have
exclusive use of protocol stdin/stdout.

OpenSSH configuration is reused. A finite-lived ControlMaster may reduce repeat
authentication and handshake cost, but it is only a performance optimization.
Session survival never depends on the ControlMaster. A request refused by an
exiting master (`mux_client_*`) is retried exactly once, which connects directly
or starts a fresh master; the remote command never ran on the refused attempt.

OpenSSH's own failures (exit 255) are classified locally from its stderr into
structured control errors: `ssh_unresolved_host`, `ssh_refused`,
`ssh_unreachable`, `ssh_timeout`, `ssh_auth_failed`, `ssh_host_key`,
`ssh_host_key_changed`, `ssh_connection_closed`, `ssh_config`,
`ssh_control_master` and `ssh_failed`. The message tells the user what to check;
telemetry records only the class, never the stderr text.

All internal remote commands invoke a fixed, internally generated POSIX shell
entry point. User-controlled Agent arguments are never interpolated into shell
strings. On macOS, OpenSSH prompts are routed through the packaged Rust
`diri-ssh-askpass`; the Engine does not parse passwords or host-key answers from
the Helper protocol channel.

Overlong OpenSSH `ControlPath` values are mapped into a short owner-specific
namespace after owner, file type, and symlink validation. This avoids Unix
socket path limits without using a shared untrusted control socket.

## Bootstrap and remote environment initialization

Diri follows the useful part of Zed's remote model: establish SSH, inspect the
remote platform, install an exact server-side executable automatically, and
then speak a structured protocol. The implementation was compared against Zed
at commit `dc2a339`, but Diri keeps its own narrower Holder boundary and does
not install a full remote editor service.

Initialization is an explicit state machine:

```text
resolve host configuration
  -> establish SSH transport
  -> probe OS and CPU architecture
  -> select an exact packaged artifact
  -> probe the installed Build ID and protocol
  -> upload to a nonce staging path when required
  -> verify length and SHA-256
  -> verify Build ID, protocol, and capabilities
  -> activate with an atomic no-replace rename
  -> capture account and cwd environments
  -> probe persistence
  -> report a sanitized readiness result
```

Bootstrap is idempotent and safe under concurrent callers. An interrupted or
failed installation may remove only its own nonce staging file. It must never
delete a validated Helper or live session state.

The packaged Helper catalog is authoritative. Diri never downloads an
executable from a URL selected by the remote host and never runs an arbitrary
installer returned by the remote host. A loose Cargo build may select the exact
current Helper next to the Engine executable, but it must satisfy the same hash,
Build ID, protocol, and capability checks.

Every stateless remote management action performs a version gate. After the app
or Engine is updated, the first remote action installs the matching Helper when
necessary. The host-management UI also exposes **Reinstall Environment**, which
forces the same verified staging and activation path without overwriting or
terminating Helpers still referenced by live sessions.

Versioned Helpers coexist:

```text
~/.cache/diri/bin/
  protocol-<major>/
    <build-id>/
      diri-remote

~/.local/state/diri/sessions/
  <session-id>/
    session.json
    holder.sock
    output.log
```

Existing sessions continue to use their creation Build ID. Garbage collection
retains every Build ID referenced by a live session. A Helper is never replaced
in place.

Required permissions are:

- cache and state directories: `0700`;
- Helper executable: `0700`;
- state/log files and Unix sockets: owner-only, with regular files `0600`.

Bootstrap validates every interpolated path component and rejects untrusted
symlinks. A missing catalog entry, corrupt artifact, unsupported target, build
mismatch, or capability mismatch fails closed and never triggers a `tmux`
fallback.

## Native Windows extension (issue #552)

The Windows desktop and Engine run natively. WSL distributions are execution
hosts reached through `wsl.exe`, using the existing Linux Helper bootstrap,
versioned artifacts, protocol and per-session Holder. The GUI is never hosted
in WSLg. Windows is not a supported remote Helper target.

On 2026-09-29 the requester explicitly directed implementation of all phases
without running tests, superseding issue #552's stop-after-Phase-0 sequence.
This authorizes implementation, not a claim that fidelity or performance gates
passed. ConPTY fidelity, native agent compatibility and Windows lifecycle
measurements remain unmeasured until captured on Windows. No fabricated result
may select native-agent fidelity or a bundled OpenConsole version.

The 2026-10-01 readiness review consolidates the foundation and runtime fixes
into one PR against current main and enables native Windows tests on both
architectures. The original no-test implementation instruction is historical,
not the current verification policy. ConPTY/Holder lifecycle tests and WSL
parsing/routing/command tests are automated; real WSL, Agent fidelity, installer
signing/update, desktop interaction and latency evidence remain release gates
in `WINDOWS.md`. Optional main-only release signing signs payloads before
installer assembly and validates the final signed installer/feed. Azure
updater trust pins a validated publisher and stable Public Trust profile EKU,
not a rotating leaf thumbprint; traditional certificates retain their exact
thumbprint pin. ConPTY has no reliable POSIX foreground/cwd/canonical-line
observation; native Windows keeps those newer shell facts unknown.

Native Windows PTYs use ConPTY and an owned kill-on-close Job per session.
Windows process exit codes preserve native DWORD bits in the existing i32 code
field (interpretable as u32), and are never POSIX signals.
Native persistence belongs to detached local Holders; killing the Engine must
not close their ConPTY or Job handles. An enclosing Job that prohibits breakaway
causes an explicit launch failure; the app does not silently inherit its lifetime.
Hosted CI runs only its detached-Holder test binary outside the runner Job via
the already available WMI process provider, without service or host configuration.
This is test scaffolding, not a product launch transport. WSL persistence retains the existing
three outcomes and does not promise survival through `wsl --shutdown`.

The platform seam is `diri-platform`, shared by the app, Engine, Holder and
clients. Local Windows IPC uses AF_UNIX in a short namespace protected by an
explicit current-user-SID DACL, rather than named pipes. Microsoft documents
that Windows enforces pathname-socket file permissions:
<https://devblogs.microsoft.com/commandline/af_unix-comes-to-windows/>.
This retains the existing byte-stream framing, nonblocking partial writes and
backpressure rules. `uds_windows` supplies the native Winsock AF_UNIX adapter;
it is already a transitive workspace dependency. No TCP listener is introduced.
The Windows async adapter registers the connected Winsock stream with IOCP.
Engine identity verification during Hello remains mandatory. Windows OpenSSH
channels do not use ControlMaster; WSL channels use the same bounded process
executor with `wsl.exe` and do not pass `WSLENV` to the distro.

Windows private files/directories use protected DACLs granting the current user
only; permissions are implemented once in `diri-platform::security`. POSIX mode
bits are not used as a Windows security boundary. State belongs under the user's
LocalAppData directory, preferences under RoamingAppData. Endpoint names are
hashed into the private short namespace to avoid AF_UNIX pathname limits.

ConPTY's API minimum is Windows 10 1809, per
<https://learn.microsoft.com/en-us/windows/console/createpseudoconsole>.
That API minimum alone is not a supported Diri release/fidelity claim. The
Windows desktop floor is build 22621, with x64 and ARM64 native packages.
The installer is per-user and versioned so updates retain live Holder binaries;
its Authenticode signer must match the running app. The feature audit,
manual fidelity capture tool, and outstanding evidence are in `WINDOWS.md`.

## Supported platforms

The Remote Helper support matrix is deliberately limited to:

```text
Linux x86_64
Linux aarch64
macOS arm64
```

macOS x86_64 is not built, packaged, tested through Rosetta, or supported.
Intel macOS probes return `unsupported-platform`.

Linux artifacts are static musl executables and are tested in minimal/older
userspaces. The macOS artifact depends only on supported system libraries and
is validated against the minimum supported macOS version. Packaging fails when
any supported artifact is missing or its manifest metadata does not match.

## Agent launch environment

Non-interactive SSH `$PATH` is not assumed to contain `claude`, `codex`, or other
Agents. Remote tools may depend on a login shell, Homebrew, `nvm`, `mise`, or
user-local installation paths.

The Helper resolves the account login shell from the remote user database. It
captures the account-login environment and the target-cwd environment through a
dedicated file descriptor so shell startup noise cannot corrupt protocol
stdout. Capture is bounded by time and size, and failure is reported explicitly.

The local Engine sends a structured launch request containing:

- `argv` as an ordered argument vector;
- `cwd` as a separately validated absolute path;
- a filtered environment map.

The PTY child executes `argv` directly. Agent launches are never assembled by
concatenating shell text.

A program that cannot be executed is reported the way a shell reports it
(October 2026, shared `diri-pty` exec path for the local Holder, its launchd
helper, and the remote Helper): the child writes `diri: <argv[0]>: command not
found` (or the `execve` error) to the PTY and exits 127, or 126 when the file
exists but cannot be run. The search uses the launch's own `PATH`. The launch
itself succeeds, so the output log, exit marker and exit facts carry the
failure like any other exit. This is not a protocol change: before, the child
aborted (SIGABRT) because the descriptors it closes include the Rust runtime's
exec-error pipe. The Engine-side tab policy for one-off commands
(`SessionRecord.commandRun`, `keepOpen`) is local-only and never crosses the
Helper protocol.

Local credentials, local Unix sockets, authentication responses, and local
process environment are not copied wholesale. Sensitive or irrelevant local
variables, including local-only `DIRI_` and `SSH_` state, are removed. The
remote account and cwd environment remain authoritative, with only explicitly
allowed launch overrides applied.

## Directory and project model

The Engine provides a unified `host.list_directories` RPC. Remote directory
selection uses the exact installed Helper's read-only `directories` command;
SSH and remote path handling never move into the desktop app.

Each request lists one directory level, returns at most 512 directories, and
bounds total scanning work. The canonical path returned by the Helper is the
authority for later navigation. A host's `defaultCwd` is used only for the
initial location and never overwrites a user-selected absolute subdirectory.
The default remote directory is the account home directory (`~`) unless the
host configuration explicitly specifies another valid directory.

Project identity includes both execution location and directory. Every session
belongs to exactly one top-level Project. The same path on two SSH hosts is two
different Projects, and project-level Agent creation inherits that Project's
host and directory.

## Agent executable discovery

Agent availability and executable overrides are target-specific: local and
each configured SSH host have independent catalog state. The Engine owns the
catalog and preferences; the Helper only reports filesystem facts from the
remote account.

Local desktop discovery and launches share a normalized PATH: captured login
shell entries first, inherited entries next, then user package-manager and
standard executable directories. Fallbacks include pnpm's old home-directory
shims and pnpm 11's `bin` layout, `PNPM_HOME`, `XDG_DATA_HOME`, Bun, Cargo,
mise, and Volta. They also apply when local shell capture fails or times out.
These local fallbacks are never added to remote launch environments.

Protocol 1.3 adds the required `executable-discovery` capability. One bounded
`executables` request carries every bundled manifest binary and any configured
override. The Helper captures the login environment exactly once, resolves all
queries directly from that PATH without spawning `which` per Agent, validates
manual paths as executable regular files, and returns both the detected and
configured resolution. An Agent launch reuses that same captured environment
and cwd, so discovery does not add a second login-shell startup.

The Engine caches each target catalog for five minutes and single-flights
concurrent scans per target. Menus render only cached facts and never execute
filesystem or SSH work. Missing Agents stay in Settings for discovery and
manual binding but do not appear in quick-create menus. A valid manual path has
precedence over PATH; an invalid override is reported while a valid PATH result
remains usable. Executable preferences and quick-create visibility are stored
in an owner-only, additive Engine configuration file.

## Owned child process birth identity

Process facts and durable terminal-state bindings must not identify a child by
numeric PID or rounded start seconds alone. The shared `ProcessIdentity` records
PID in the execution host's PID namespace plus explicit platform-native units:
Linux boot UUID, `/proc/PID/stat` start ticks and clock tick rate; macOS boot
session UUID and the full libproc start-time seconds/microseconds. Stable v1
canonical bytes bind those fields without depending on JSON field order.

The existing PTY owner captures birth once after spawn and before any reaper can
release that PID. It never learns a replacement identity lazily during adoption.
Local `HolderStat` adds optional `childIdentity`, returned only when host-local
observations before and after the stat facts match the captured birth. Missing,
unreadable, inconsistent or old-Holder identity means unsupported identity-backed
facts; consumers fail closed instead of inventing a birth from `childPID` or
`startSec`. The legacy `foregroundPID` value remains a foreground **process group**
ID and must not be exposed as an individual process PID.

OS observation lives in the existing minimal `diri-pty` crate, with a direct edge
to the already-used `diri-proto` identity model; no new package, polling loop,
controller, observer or Holder attachment is introduced. Observations are bounded
and made on the execution host. This first additive slice covers local Holder
facts; remote identity projection and process-detail inspection need their own
capability boundary before they can claim support. Identity is not authorization
to inspect or signal an unrelated process.

## Holder and process lifecycle

The Holder owns the PTY master, the Agent child/process group, terminal state,
controller state, and the session socket. A Bridge is a short-lived adapter:

```text
SSH stdin/stdout <-> remote Unix socket <-> Holder
```

When an SSH channel disconnects, the Bridge exits. If host policy permits
detached user processes, the Holder and Agent continue independently.

The Holder socket lives under `$XDG_RUNTIME_DIR/diri` when that is set and
under `${TMPDIR:-/tmp}/diri-remote-<uid>` otherwise, named by a hash of the
Session ID. sshd does not give every session the same environment, so the
Engine's fixed command for every Session-scoped Helper call (launch, inspect,
kill and attach) checks which root actually holds the Session's socket and
adjusts `XDG_RUNTIME_DIR` before it execs the Helper; the Engine cannot build
those commands without it. This works for every Helper build, including Holders
already running. Launch never resets a Session whose Holder lock is held: when
the socket is not under its root it fails with `holder_unavailable` instead of
deleting the live Holder's state and starting a second Agent. The Engine's reconnect
backoff resets only after a Bridge reaches a live Holder. Spawning `ssh` does not
count as progress, so an unreachable Holder backs off to 30 s and does not
respawn its Bridge in a tight loop.

Application exit follows explicit lifecycle rules:

- with no active sessions and no other control responsibility, the app asks the
  Engine to persist and exit; idle local holder-management processes also exit;
- with a live local session, the local Engine, Holder, and Agent remain because
  they are necessary session owners;
- with a live remote session, the remote Holder, guard, and Agent remain, while
  the local Engine remains only when required for local orchestration, status,
  or an active Bridge;
- no process is retained merely to make the next app launch faster;
- cached Helpers and manifests are files, not background services;
- `diri-node` runs only when the user explicitly enables that separate mode.

First-party Claude and Codex manifests execute the Agent directly. After the
Agent exits, the Holder does not fall back into a login shell. Normal exit,
signal exit, external exit, and Holder failure are reported distinctly so the
desktop can detach the terminal and remove the corresponding Agent row. Engine
restart/adoption preserves still-running sessions.

## Persistence capability

`setsid()` or double-forking does not guarantee survival after SSH logout on
every Linux host. PAM or `systemd-logind` policy may kill all processes from a
login session.

Each host is therefore probed rather than assumed. Diri closes any finite-lived
bootstrap ControlMaster, launches a temporary Holder over a non-multiplexed SSH
connection, waits for that underlying connection to close, reconnects over a
second non-multiplexed connection, checks the process identity, and cleans up
the test session. The result is one of:

```text
native-detach
user-supervisor
non-persistent
```

Behavior is fixed:

- `native-detach`: use the ordinary lightweight Holder;
- `user-supervisor`: use only an already available, no-configuration transient
  user supervisor;
- `non-persistent`: allow the session but display a persistent **No detach**
  warning because SSH disconnect may terminate it.

Diri never installs a service, persistent user unit, or LaunchAgent; never calls
`sudo`; never changes PAM, `sshd`, or linger configuration; and never falls back
to `tmux`.

## Terminal state and reconnection

A bounded raw output log is not sufficient to reconstruct arbitrary full-screen
terminal applications. The Holder therefore maintains authoritative terminal
state continuously:

```text
PTY bytes -> shared terminal parser -> Grid + Cursor + Modes
```

On attach, the Holder sends a `FullSnapshot`, followed by sequenced incremental
updates. A controller that negotiates `grid-resume-v1` (protocol minor 17) may
instead receive only the rows its existing grid lacks; see
[Grid resume](#grid-resume-protocol-minor-17).
A snapshot contains only the visible grid, cursor, modes, dimensions,
and sequence. Mouse state preserves the selected tracking regime (off, DECSET
1000, 1002, or 1003) independently from legacy/SGR coordinate encoding. The
wire mode byte retains its historical any-mouse bit and uses previously unused
bits for those details. A live protocol 1.3 Holder exposes only the historical
bit, so the Engine preserves those details as unknown: it does not synthesize
button or motion reports, while wheel intent remains encoded by that Holder's
authoritative parser. A `Scroll` frame for a program on the alternate screen
that does not read the mouse becomes Up/Down arrow keys (alternate scroll,
DECSET 1007, cursor-key mode honoured) in Helper builds that include it; an
older live Holder keeps ignoring that wheel. No frame or capability changes.
A controller encodes wheel reports for a program whose mouse details it
knows, with modifiers and the sideways axis, and sends them as mouse input
like its clicks. SGR-Pixels reports (DECSET 1016) ride mode-byte bit 6 beside
the SGR bit, in `FullSnapshot` and `GridDelta` alike: a peer that predates
the bit reads plain SGR and keeps sending cell reports, which is what every
build did before 1016 was recognized, so no capability or minor is needed.
Pixel coordinates are zero-based in 16×34 nominal cells, the same cell the
Helper already reports in `ws_xpixel`/`ws_ypixel`. Scrollback is bounded to 4 MiB and served on demand
through `Scroll`. Raw output is bounded to 32 MiB.

On-demand history reads use the Engine's bounded background-request pool. The
Engine pins a read handle to the original Session and releases the Registry
before sending or waiting for the remote request. A slow history reply must
not hold up the control connection, terminal input, or grid publication for
any session. Removing or replacing a Session does not retarget an in-flight
read to the replacement. This is an Engine scheduling rule; live Helpers need
no protocol or binary update.

The PTY reader must never block on a client. The Holder uses bounded queues. It
coalesces background output for no more than 8 ms, while up to two grid
publications after interactive input bypass that wait (one trailing publication
may already be in flight before the actual response). Output that follows a
pause is published on its leading edge: once the last diff is at least 8 ms
old, a pending diff goes out after 1 ms of PTY quiet instead of waiting out the
interval, so a background program's lone line leaves the Holder about 1.4 ms
after it is written rather than 8 ms. Output that never pauses for 1 ms is
still published at most once per 8 ms, and a batch that leaves fewer filled
cells than the last publication (an erase whose redraw may follow) keeps the
whole 8 ms interval. The exception is a line edit: when the only row holding
fewer cells than at the last publication is the row of the visible cursor (a
backspace-erase, a kill to end of line, a progress line rewritten shorter),
no redraw is coming, so the diff goes out on the leading edge like output
that adds. Hidden cursors (full-screen programs mid-draw), scrolls that shorten
other rows and resizes keep the hold. The local Engine pump applies the same
predicate (`HeadlessScreen::lost_cells_only_on_cursor_row`, shared through
`diri-terminal-state`). This is a Holder-only timing rule with no protocol change
or capability; Holders launched by older Helper builds keep the 8 ms trailing
wait until their session is relaunched with a new Helper. If a destructive repaint
temporarily removes screen content, the Holder instead gives its redraw bytes up
to 16 ms to arrive, returning immediately when they do. Concretely: when a
batch's PTY output leaves fewer filled cells than the batch opened with (what
the last publication showed), and it did not end on a closed synchronized
update, its diff is due 16 ms after the batch opened, and the keystroke fast
path does not bypass that; as soon as the content is back the ordinary rules
apply again. A keystroke may remove up to one row's worth of cells (backspace,
kill line) without counting as a repaint, and additive output never does.
Neither that allowance nor the line-edit exception ends a hold an erase already
opened: a PTY may deliver one redraw in several reads, and a screen that is
still one row short, or short only on the cursor's row, is a redraw whose end
has not arrived. A repaint that ends with fewer cells than it started with
therefore waits out the 16 ms when its erase and redraw arrive in separate
reads. This
mirrors the local Engine pump's partial-repaint ceiling; the local pump's
longer grace for an entirely blank screen is not copied, so remote output is
never coalesced for more than 16 ms. The hold is Holder-only timing with no
protocol change or capability: Holders launched by Helper builds before
protocol minor 20 do not hold (they published a keystroke-triggered erase at
once and a background one after 8 ms) until their session is relaunched.
Measured through a fake `ssh` with 25 ms each way, a repaint whose redraw
followed its erase by 2 to 10 ms reached the Engine attach as an erased frame
in 28-30 of 30 keystroke-triggered trials before the hold and in 0-1 of 30
after it (see `measure_remote_destructive_repaint`). When no client is attached, it
continues parsing terminal state but does not construct or serialize diffs. If
an attached client falls behind, stale updates are discarded and the connection
is reseeded from a complete snapshot after reconnect.

The Engine reconciles raw-output offsets before feeding any local observer:
duplicates are skipped, overlaps feed only the unseen suffix, and a forward gap
on the live stream forces reconnect. Bounded replay may contain a gap because
the Holder follows it with an authoritative `FullSnapshot`; replay bytes are
logged for continuity but never treated as a second live status observation.

One owner/event loop handles PTY drain, terminal parsing, diff construction, and
attach writes. The hot path does not put an `Arc<Mutex<Terminal>>` across tasks.
Buffers are reused where practical, and idle Holders do not poll, heartbeat, or
run GC.

### Remote responsiveness under contention

Remote lifecycle RPCs run in the existing bounded control-worker pool. The
Registry reserves a launch identity, releases its lock for SSH and Session
construction, and installs the completed Session under the lock. Stop pins the
original Session, performs SSH and pump cleanup outside the Registry, and
removes only that same owner. Existing per-session operation guards serialize
resume, fork, archive, removal, migration, account continuation, and startup
restore. Restore rechecks the current record under that reservation. Unrelated
input, screen reads, and Hello requests remain available during these operations.

Interactive SSH stdin is nonblocking. The existing remote pump polls pending
writes alongside stdout, using a wake socket when an interactive caller queues
work. Each flush writes at most 64 KiB. The queue bounds encoded frames to 1 MiB
plus 4 KiB of framing allowance, with a bounded copy of wholly unwritten input
for reconnect. Queue overflow rejects the new operation before accepting bytes;
the binary attach closes on input errors rather than silently swallowing them.
Pending frames retain their exact written prefix. Input received during the
Hello handshake stays behind the reconnect batch until control is granted.
One write goes out as consecutive `Input`/`Mouse` frames of at most
`MAX_INPUT_FRAME_BYTES` (64 KiB, `diri-proto` `remote_pty`), queued all or
none; a write larger than the whole queue is rejected as invalid input.

The Holder applies backpressure instead of failing a paste: once 1 MiB of input
waits for a program that is not reading its terminal, it stops reading the
controller socket until the PTY drains, so further input waits in the socket,
Bridge and SSH channel and finally the Engine queue above. Frames already
decoded are always accepted (older Engines send single frames up to 1 MiB), up
to a hard bound of 1 MiB plus one maximum frame. A controller request that
fails without harming the session — input refused because the enhanced
keyboard state is unknown, an image request over the outbound bound, a
scrollback page that cannot be encoded, or that hard input bound — is answered
with a non-fatal structured `Error` and the connection keeps being served;
every Engine already continues on non-fatal errors. A `ScrollbackResponse`
carries at most `max_scrollback_response_rows(cols)` rows (8 MiB of encoded
rows), so wide terminals get shorter pages instead of an unencodable frame.
Wholly unwritten input may
be replayed after reconnect; a partially written effect is never replayed and
an uncertain asynchronous delivery fails the session transport explicitly.
Wheel intent is ephemeral; resize retains the latest pending size. This needs
no new writer thread or wire version and supports existing Helper builds. A
Holder likewise applies only the last of valid `Resize` frames that arrive
adjacent in one read, so a burst over SSH costs one PTY resize, reflow and
Full Snapshot; a malformed `Resize` is still rejected.

A Holder drains at most 64 KiB per owner-loop turn and yields when two
milliseconds have elapsed between reads. Input, attach writes, and due grid
publication are serviced between turns even if PTY output stays readable.
On Agent exit, the Holder reaps its guarded process group but retains the PTY
reader until its remaining output is consumed. The final output and grid
precede the exit event.

Routine offset, dimensions, and controller-epoch checkpoints now use a shared
bounded persistence primitive in `diri-pty`. Each remote Engine client and
Holder has one sleeping worker with a 128 KiB stack, one immutable snapshot in
flight, and at most one latest snapshot pending. No PTY, parser, grid, or
connection moves to that worker. It does not hold the submission lock during
filesystem operations and has no idle timer or periodic wakeup. Holder write
failures wake the owner through a pollable socket and fail closed. Engine
binding write failures retain the existing best-effort recovery-offset policy.

Initial Holder identity is durable before launch succeeds. Routine on-disk
inspection metadata may lag the authoritative in-memory state while disk I/O
is in flight. Final exit waits for the ordered checkpoint fence; Engine close
fences its binding writer before removal or replacement. A stale client cannot
submit after that fence, and binding updates validate the incarnation. The
metadata worker shares the existing launch lock with launch, kill, and GC.
Management kill acquires that lock before signaling the Holder, so it cannot
interrupt a checkpoint and leave a nonce file behind. It publishes final state
only after the old Holder has released its ownership lock, then revalidates
the incarnation under that lock. An
old Running checkpoint cannot overwrite the final management exit.

These scheduling changes add no protocol schema. Engine improvements apply
to surviving remote sessions after an Engine update; Holder scheduling changes
apply to newly launched Helper processes. Live Helpers retain their original
Build IDs and are never overwritten or restarted to apply an optimization.
See the 2026-09-15 regression measurements in [PERF.md](PERF.md).

### Bounded output log (format 3)

New Holders use one fixed-layout circular `output.log`: 512 pages of 64 KiB
payload, each with two 64-byte commit headers, plus a 16-byte format header.
The payload remains bounded to 32 MiB; format overhead is 65,552 bytes. Pages
are reused in place. Append never creates, renames, truncates, deletes, or syncs
a file. There is no additional worker, queue, or copy of retained payload.
Measurements rejected rename-based segments: even deleting smaller files
occasionally blocked the measured VPS owner loop for tens of milliseconds.

Each page records its absolute offset, committed length, and SHA-256 of the
offset plus payload prefix. Append writes new payload then alternates between
two commit headers. The incremental hash is updated once per byte. Only after
the complete header write succeeds may output reach the parser or controller.
A killed append can recover the previous complete prefix; an interrupted page
reuse may evict the oldest page, but never invents replacement output. Open
validates both candidate commits, chooses the newest valid one per slot, and
rejects gaps or corrupt interior pages. Replay crosses page boundaries and
clamps evicted offsets to the retained floor.

The initial file/header is synced before launch succeeds; final exit syncs the
file after draining all PTY output. As with ordinary appends before this change,
host power loss can lose unflushed output. Rotation no longer introduces an
incidental mid-session sync. Existing format-1 logs remain readable without
conversion; format 2 was an unshipped segmented prototype and is rejected by
this build. New Holders write format 3. Live Holders retain their exact original
binaries and formats. Reset and GC still remove the single known regular file.

The shared terminal core recomputes its 4 MiB history-cell allowance when the
column count changes, including when the primary screen is inactive. Narrowing
increases the row allowance before reflow; widening trims after reflow so rows
that merge are not prematurely discarded. The allowance applies to retained
history cells, not total process memory, allocator capacity, or visible grids.

VTE 0.15.0 is pinned under `vendor/vte` with a single allocation change: its
synchronized-update buffer grows on first use instead of reserving 2 MiB for
every terminal at construction. It retains capacity for subsequent frames.
The byte limit, timeout, parsing, and synchronization semantics are unchanged;
the tradeoff is allocation during the first synchronized frame. The vendored
source and workspace dependency configuration participate in the default
Helper Build ID. This adds no parser implementation or runtime dependency.
See `vendor/vte/DIRI-PATCH.md` and the 2026-09-06 measurements in `PERF.md`.

The vendored terminal parser allocates its pristine alternate grid on first
screen entry, at the current dimensions. It retains that grid for subsequent
switches and applies the existing cursor, erase, resize, reset and history rules.
For a new 80×24 core this removes 46,848 requested heap bytes; first alternate
entry pays that allocation instead. Snapshot format is unchanged; retained
history follows the stored-representation policy below. This parser source already participates in Helper Build
IDs; existing Holders retain their original allocations until they exit.

Spare parser history rows are allocated in batches sized by row bytes, capped at
1,000 rows and approximately 64 KiB of new cell/row storage (at least one row).
Required visible/history rows are always allocated. This bounds the eager reserve
at first scroll in the dense comparison configuration without changing its
history allowance or serialized grid representation. Existing vector capacity and reflow-retained rows
remain separate from this reserve target. Smaller batches trade more occasional
growth operations for lower memory; the resource and throughput harnesses verify
that tradeoff. Parser source participates in the Helper Build ID as above.

### Lossless compact history

The Engine and Remote Helper enable process-local compressed row blocks in the
existing parser. Editable recent rows remain directly accessible; cold history
uses typed Cell style palettes, UTF-8 scalars and style runs followed by DEFLATE.
Row occupancy, flags, colors, links and combining marks survive exact round trips.
There is one parser and no background compression task or terminal lock.

History depth is bounded by a 4 MiB stored-history allowance, not a row count:
compressed payload, allocated block/row indexes, the line index of history whose
column change is deferred, and editable history cells. A ceiling of 150,000
physical rows bounds row-proportional work for near-empty output; typical agent
and build output reaches the byte allowance first (about 120,000-185,000 rows at
80 columns, 70,000-115,000 at 200; incompressible truecolor output about 3,800
at 80). Discard only oldest history when either limit is reached. Once the byte
allowance evicts, each new line recycles the oldest row, as at the row ceiling;
when stored history falls 1/16 below the allowance, history grows again.
Visible cells, cell-extra heap allocations, temporary codec/read/reflow work and
caller-owned response buffers are separate from this allowance. A resize does
not evict by row count: when re-wrapping needs more physical rows (a narrower
screen, or fewer screen rows), the row limit rises to the rows the reflow
produced, up to four times the ceiling, and returns toward the ceiling as
widening, a clear or the byte allowance leave fewer rows. New output then
recycles the oldest row at that limit; the byte allowance still bounds what a
reflow stores. History capacity no longer shrinks merely because the terminal
becomes wider. The Remote Helper uses the same core, so its scrollback stays
bounded by the same 4 MiB.

Exports taken under the screen lock carry only the newest 10,000 history rows:
the Engine checkpoint (so adoption after an Engine restart restores those rows,
within read admission) and the whole-text `session.read_scrollback` (its
`firstRow` marks the start). Deeper rows remain readable through paged
scrollback reads.

History reads decode bounded row blocks and release caches at exclusive borrow
boundaries. Resizing untouched hard lines retains compressed payloads and pads
only rows requested by a reader. Wrapped lines and edits retain the existing
parser reflow algorithm. Shared index ranges split for wide reads and coalesce
where possible when narrowing; this does not change terminal semantics.

This is not a parking/checkpoint format and does not change a wire codec or
on-disk state. `flate2`, already present in the lockfile, supplies compression
instead of a new compressor implementation; serde/serde_json supply the typed
internal layout. The dense feature configuration remains for differential tests
and benchmark comparison only. Shipping Engine and Helper builds use the default
compact configuration. Parser and dependency changes participate in Helper Build
IDs; live Holders keep their original code and allocations until they exit.

Acceptance covers actual-parser scrolling, partial regions, editing, both screens,
reset and resize/reflow differentials; bounded history reads; checkpoint/adoption
and Helper Scroll; high-entropy storage-budget eviction; and paired CPU, latency
and requested-heap measurements. See `docs/verification/compact-history` for raw
results and metric boundaries. Existing Helper/UDS latency gates remain unchanged.
No transport or controller-lease migration is implied.

### Local Holder input compatibility

The durable local Holder is outside the remote Helper wire protocol, but it
shares the survival invariant: an application upgrade must not abandon a live
Holder and Agent. Local input therefore starts with an additive `streamVersion`
negotiation over the legacy JSON request interface. A new Holder accepts version
1 and keeps the Unix connection open for bounded binary input and resize frames,
acknowledging each operation. An old live Holder rejects the unknown operation
in its normal way; the new client then pins that Holder to legacy JSON/base64
requests. Control and lifecycle operations remain independent request/response
connections. A stream error after a frame may have reached the PTY is reported
without retry, so a keystroke can never be duplicated. On Apple platforms the
dedicated input thread uses interactive QoS so persistence does not trade a
faster socket acknowledgement for slower end-to-grid delivery. The local
daemon's held-output follower is raised only while the session is recently
attached or receiving input, then returns to default QoS.

Local output-stream negotiation also respects surviving Holder versions. A
completed rejection is remembered for the attached session lifetime, and the
Engine keeps following its durable log without probing on every wakeup.
Transport failures and interrupted supported streams remain retryable. This
changes no local or remote wire format and never replaces a live Holder.

The local output stream additively accepts `resumeFrom`, the first offset the
Engine has not parsed. A Holder that understands it answers `resumed: true` and
serves the bytes between that offset (or its log's oldest kept byte, if later)
and its live offset from its own log before the live frames. The Engine owns
the session's terminal state; it is not a display client. So while it keeps
taking bytes, backlog or queue, the Holder waits for queue room before reading
more from the PTY: a program that prints faster than the Engine parses is paced
to the Engine, as a terminal emulator's own reads pace it, and can no longer
lap the 32 MiB session log and have output silently skipped. A slow Engine
is never given up on: while its stream stays connected the Holder leaves the
PTY unread and the kernel pauses the program, however long a parse pass takes
on a loaded machine. The program runs free only once the Engine hangs up (its
socket closes) or the session is dying (kill-tree, SIGKILL, or the child has
exited) and the Engine has then taken nothing for 500 ms, so a killed leader
can still drain and exit; the Engine resumes from its offset when it returns.
Display clients are unaffected: they attach to the Engine, whose
bounded per-client queues still drop stale diffs and reseed with a Full
Snapshot. An older live Holder ignores `resumeFrom` and omits `resumed`; the
Engine keeps its previous behaviour for that Holder (follow the log, subscribe
at the live offset once drained). The remote Helper protocol is unchanged: the
remote Holder feeds its parser on the loop that reads its PTY.

The local Holder's `OutputLog` writer retains no raw-output ring: no Holder
operation reads it. Durable file output, offsets, rotation and exit markers
remain unchanged; the separate bounded live-output queue still serves attached
Engines. The Engine and remote Helper retain their existing history/output
budgets. Existing Holder processes keep their original allocations until their
sessions end naturally.

## Controller lease

The completed baseline permits exactly one live attach/controller. A new attach
atomically increments the controller epoch and revokes the previous attach.

Only the current epoch may send:

- `Input`;
- `Resize`;
- `Signal`;
- `Scroll`;
- session termination requests.

Input and signals are at-most-once effects. If a write fails before accepting
any frame byte, input may be retained for a later controller lease. A partial
write or lost flush acknowledgement has an unknown outcome: the Engine surfaces
the transport error and never queues or replays that effect.

Stale epochs fail with a structured protocol error. Multiple read-only observers
are a future enhancement and are not part of the completed baseline.

## Terminal interaction metadata (September 2026)

Terminal quality-of-life interactions remain desktop-owned: link discovery and
activation, selection, copying, menus, paste review, export, and keyboard modes
run in `diri-app` / `diri-term`. They do not execute SSH or change controller
ownership. The existing local Engine RPC serves retained terminal rows.

The local `session.read_scrollback` response includes optional sparse `textCells`
row mappings from Unicode scalar indices to half-open terminal cell ranges.
Text omits wide-glyph filler cells and retains combining marks; the mappings
keep find highlights aligned with the original cells. Ordinary one-cell text
omits this field. Clients accept an absent field using the older cell-aligned
text contract. This is an additive local control response, with no Helper
protocol, controller, snapshot, or history-budget change. Live-grid search uses
the existing annotations and the same `unicode-width` 0.2.2 width rules as the
shared parser; making that existing transitive dependency direct in `diri-term`
avoids a separate, inconsistent width table.

Find over a remote session's history (September 2026) uses the same rule. The
local Engine answers `session.capture_find` for a remote session by reading the
newest rows the capture budget allows through the existing on-demand
`ScrollbackRequest`, at most 1024 rows per request, and assembling one
contiguous tail that ends at the visible grid. Absolute rows never renumber, so
output arriving between reads only adds rows that a further read picks up; a
bounded number of reads keeps a fast-printing terminal from being chased, and a
resize or reset between reads fails the capture. There is no Helper protocol,
capability, controller, snapshot, or history-budget change, and nothing new is
retained on the remote host. A Helper that cannot serve the rows makes the
capture fail, and the client falls back to searching the mirrored screen, which
is what every remote session did before.

Find over a local session's whole history (October 2026) adds the local control
method `session.find_history`: one bounded page of matches per request, walking
from a stable row toward older output, with the Engine holding the screen lock
for one run of 128 rows at a time and keeping no search state between pages.
Stable rows count from a per-grid `history_origin` (rows that have left history
from its oldest end) added to the vendored parser; local `session.capture_find`
replies carry it as an optional `historyOrigin`. Remote sessions deliberately
stay on the capture path above: the Helper gets no search request or
capability, and remote captures omit `historyOrigin`, so the client never asks
for older pages. A remote search would either page every history row over SSH
to the Engine or add a Helper search protocol; neither is part of this baseline.
The parser change alters the Helper Build ID only; live Holders keep their
binary and no frame or on-disk format changes.

Global search (November 2026) adds the local control method `search.global`:
one bounded request that scans every session's grid the Engine already holds,
newest row first, a run of 128 rows per screen-lock hold, sessions advancing in
turns on a few scoped threads, until a time budget; what it did not reach comes
back as per-session cursors the client may resume. It keeps no index and no
state between requests. It also matches messages of live local Claude Code and
Codex conversations through a bounded per-file transcript cache that is
dropped three minutes after the last search. Remote sessions are searched only
on the visible screen the Engine mirrors and their hits say so: their history
lives on the host, and reaching it would mean paging every row over SSH or a
Helper search request. Neither is added: there is no Helper protocol,
capability, frame, or on-disk format change. The row search lives in the shared
parser crate but only the Engine calls it, so a Helper Build ID change from it
is incidental, as with the parser change above.

The shared terminal parser additionally retains OSC 8 targets, soft-wrap facts,
wide-cell continuation facts, combining characters, and OSC 133 A prompt-start
marks. These are terminal screen facts; the Holder does not infer commands,
execute shell hooks, collect exit-code histories, or orchestrate workflows.
Prompt marks are ignored on the alternate screen. Shell prompt navigation is a
client interpretation of retained marks, not Agent status or hook ingestion.
Shells must emit OSC 133; no remote shell configuration is installed.

Agent message navigation is likewise a desktop interpretation and adds no
frame, capability or Helper state. Inline Agents leave their transcript in
retained history, which the app reads through the existing paged history RPC
before scrolling its own view. Full-screen Agents keep their transcript on the
alternate screen, where the terminal retains nothing above it; the app sends
them the ordinary wheel frames a trackpad would through the attached
controller, plus PageUp/PageDown for an Agent that scrolls its transcript with
them (Claude Code). Those keys travel as raw terminal bytes on the existing
mouse frame, which the status reducer and prompt tracking never read as
typing. The app reads each redrawn grid until the message is in view, while
the pane keeps painting the screen as it was; the user's own input, wheel or
selection ends a jump in flight and shows the live screen.

Protocol 1.6 advertises optional `terminal-annotations-v1`. Grid flag bit 2 adds
an extension version byte (1), a big-endian u32 byte length, and bounded JSON
row annotations after the unchanged RLE rows. Unknown versions, invalid spans,
control characters in destinations, and oversized metadata fail decoding.
The extension is capped at 256 KiB, targets at 2048 bytes. Exporters budget
annotations per response; targets exceeding the available annotation budget
remain ordinary text. Semantic wrap/prompt/wide bits are additive style bits.
Scrollback carries optional row-aligned metadata under the same negotiated
version. A pre-1.6 controller receives the original grid form; a new Engine
attaching to an older live Holder sees missing annotations as unavailable,
never as fabricated link or prompt facts. Required transport capabilities and
all existing fail-closed bootstrap checks are unchanged.

Full snapshots still contain only the visible grid and its annotations, cursor,
modes, dimensions and sequence. History remains on demand. GridMirror, deltas,
coalescing and slow-client full reseeds preserve annotation changes even when
visible labels do not change. Checkpoint version 4 persists visible and history
annotations; versions 2/3 remain readable with unavailable optional metadata.
Oversized checkpoint annotations cause a cache-write failure, retaining the
existing raw-log recovery path rather than persisting partial link state.

VTE's OSC dispatch calls one new `mark_prompt` Handler method. The vendored
alacritty_terminal 0.26.0 adds one cell flag and marks the cursor cell in that
handler; its existing erase, scroll, resize and synchronized-update processing
own marker lifetime. This small parser extension avoids a second parser or
raw-output cursor guesses. Both vendored sources participate in the Helper
Build ID. There is no new runtime dependency.

The desktop's existing reading cache is bounded by 4 MiB of cells instead of
512 rows, so selection can span the Engine's retained history. URI metadata is
bounded on transport and pruned alongside cached rows. Only active edge drags
run an autoscroll timer; hover keys use cell/content/viewport revisions without
cloning the reading cache. No idle Holder timer or new Holder task is added.

Acceptance adds metadata codec rejection and compatibility tests, annotation-
only deltas, synchronized prompt marks, erase/scroll/resize and checkpoint
round trips, selection and paste tests, and desktop interaction verification.
The existing release performance, persistence, lease, and real-SSH gates remain
mandatory.

## Shell command marks (October 2026)

This revises the September statement that the Holder collects no exit-code
history. The shared parser now also keeps OSC 133 B (input start), C (output
start) and D (command end) marks, next to the existing A prompt marks, as
flags on the cell under the cursor when each arrives. A D mark records only
passed (status 0), failed (any other status) or unknown (no usable status);
the numeric status is not retained. There is no list, counter or history
beyond the cells themselves: marks share the grid's erase, scroll, reflow,
4 MiB history and alternate-screen rules (ignored there), so they are screen
facts in the same sense as prompt marks. The Holder still infers no commands,
runs no shell hooks and installs no shell configuration.

The marks travel as additive style bits 11-14 (`INPUT_START`, `OUTPUT_START`,
`COMMAND_SUCCEEDED`, `COMMAND_FAILED`; both end bits mean unknown) in the
existing u16 cell style, through full snapshots, deltas, scrollback, GridMirror
and checkpoints unchanged. No protocol minor, capability or checkpoint version
is added: a new Engine attaching to an older live Holder receives no new marks
and shows no command status, never a fabricated one; an older Engine ignores
the bits. The vendored alacritty_terminal cell flags widen from u16 to u32 to
hold them; the cell stays 24 bytes and the in-process compact history stores
flags as a varint. New Helper sources change the Build ID as usual.

Command interpretation stays on the desktop: the pass/fail gutter mark beside a
finished command's prompt, Select/Copy Command Output on a command under the
pointer, and Copy Last Command Output (read through the existing scrollback
RPC). Local terminal tabs running zsh or bash get the marks from the Engine's
shell integration (October 2026): the login shell keeps its argv and login
semantics, and only its environment changes (`ZDOTDIR` to a `.zshenv` shim that
restores it before any user file runs; a one-shot `PROMPT_COMMAND` bootstrap
for bash). Settings can switch it off. Remote shells and Agent wrappers are
unchanged: remote shells must still emit OSC 133 themselves (fish 4 does by
default). Shipping the scripts to remote hosts is deferred: it would make the
Helper install shell scripts, which this baseline does not.

## Engine-owned orchestration message delivery (September 2026)

Initial prompts are pasted and submitted at most once. Screen echo, composer
changes, and fresh Agent signals may confirm acceptance; their absence cannot
prove that input was discarded. The Engine never clears/retypes a prompt or
sends another Enter because a confirmation timed out. An uncertain initial
delivery identifies the existing session and instructs the caller to inspect
it rather than resend or spawn a replacement. This deliberately replaces the
old screen-based retry policy, including retries intended to recover swallowed
startup input. Startup readiness still gates the first attempt; PTY input alone
cannot guarantee exactly-once application consumption.

MCP `send_prompt` and `report_to_parent` use the additive local Engine method
`session.deliver_message`. It reserves a receipt durably before writing input.
Sender session, target session, and message ID define one logical message.
The MCP bridge derives a stable ID from normalized content when omitted; an
explicit `message_id` allows an intentional repeat. Returned IDs can be passed
back unchanged. Repeating the same identity returns its receipt; changed text
or submit mode with that identity fails with `message_id_conflict`. Attribution
uses stable session IDs so renaming a sender cannot change a retried payload.

Receipts survive MCP and Engine restarts in owner-only
`message-receipts-v1.sqlite` beside the Engine socket. The versioned table stores
only identity/content hashes and `sent`/`unknown` outcomes, never prompt bodies.
A reservation interrupted by a crash, partial input, or lost acknowledgement
remains unknown and is never replayed. `sent` confirms input transport, not Agent
execution or completion. Receipts do not expire; at 100,000 entries new messages
fail closed instead of forgetting old identities. Existing identities remain
queryable. Missing Engine support, corrupt storage, and unsafe paths fail
closed; the MCP bridge never falls back to untracked text input.

This is local Engine orchestration over the existing local and remote input
paths, not remote MCP forwarding. Raw interactive `session.send_text`, Helper
protocols, controller leases, and Holder ownership are unchanged. SQLite and
SHA-256 reuse workspace dependencies; the MCP bridge adds the existing `sha2`
dependency for stable content identity. There is no Holder cache, timer, or lock.
The receipt work uses the existing Engine input serialization. A 100-message
debug measurement on macOS recorded median 5.0 ms / p95 9.7 ms receipt overhead
and a 36 KiB database; the existing 30 ms paste/Enter settle is separate.

Acceptance covers accepted input with no visible echo, delayed composer
repaint without extra Enter, repeated and concurrent MCP calls, intentional
repeats, conflicting identities, durable reopen/crash reservations, and
corrupt/symlinked storage. Existing remote at-most-once transport gates remain.

### MCP request lifecycle and waits

The Rust MCP bridge verifies `Hello.proto` and the explicit Rust `engineKind`
on every Engine connection before issuing a tool request. Missing, legacy, and
unknown identities fail closed. This verification shares the operation's deadline
and cancellation scope. Tool arguments are validated against the advertised
schema before discovery, authorization, or effects; invalid optional values do
not silently choose defaults such as submitting text or selecting a local host.

Each stdio MCP process admits at most eight concurrent read calls and an ordered
mutation worker with eight queued mutations. Excess calls fail before dispatch.
The input loop remains available for protocol startup, ping, and cancellation.
Cancellation closes a read call's Engine sockets or suppresses a queued mutation
before it starts. Once a mutation starts, cancellation cannot promise to undo its
effects and does not interrupt it. EOF cancels reads and drains accepted mutations.
These are MCP cold-path resources; they add no Holder task, parser, or lock.

Wait tools use a bounded event subscription followed by an authoritative snapshot,
then re-read on updates/removals/drop markers. This closes the snapshot/subscribe
race. A removed child is reported separately and does not settle another working
child. Single-session waits stop on exit/removal even when the requested status
cannot be reached. Waits observe current status, not a particular message's
completion. Requests use absolute deadlines across partial frames and event
traffic, and cancellation releases the local subscription connection.

Acceptance adds real MCP subprocess tests for ping during blocked calls,
cancellation, mutation ordering, overload, initialization, version negotiation,
and oversized-frame recovery; fixture Engine tests cover wait races, validation,
identity rejection, and deadline enforcement. A 50-ping debug sample while a tool
was blocked measured approximately 37 microseconds median / 77 microseconds p95.
See [the MCP reliability audit](docs/mcp-reliability-audit.md) for scope and limits.

### Durable spawn and explicit task completion

The local Engine now owns additive tracked-spawn and task receipts, as specified
in [MCP task reliability](docs/mcp-task-reliability.md). It reserves a session ID
before a tracked spawn has effects; retries return that identity and never
repeat a launch whose outcome is uncertain. Worktree/bootstrap interruption is
reported as failed/unknown and requires inspection, not automatic recreation.

Task assignment, delivery, explicit Agent acknowledgement, and explicit task
results are distinct. Only the assigned Agent can report that task's outcome;
terminal status never substitutes for a task result. These journals, MCP tools,
and task events belong to the local Engine. This is a separate orchestration
enhancement, not a Holder task queue, remote hook service, or MCP forwarding.
Existing Helper protocol/artifacts and controller ownership remain unchanged.

The continuous remote gate adds dropped-reply retries, cancelled waits, and
Engine-instance/SSH teardown and adoption through a disposable real OpenSSH
endpoint. Deterministic Agent fixtures exercise exact task IDs and preserve the
same remote process/incarnation across restart; no native provider completion
is inferred. Native provider behavior and physical WAN outages remain distinct
manual acceptance checks.

## Wire protocol

`diri-proto::remote_pty` is the versioned protocol authority. Protocol 1.3
declares terminal, session management, environment capture, directory listing,
batched executable discovery, persistence probing, and atomic activation as
required capabilities. Protocol 1.4 additively preserves granular mouse
tracking/encoding bits and the raw mouse-input frame while retaining the old
any-mouse compatibility bit. Protocol 1.5 additively reports the PTY foreground
process group (`HelloAck.foregroundPid` and `ForegroundProcess`) so the Engine
can distinguish an idle shell from a foreground job. Plain-shell sidebar
indicators remain hidden; foreground Agent indicators follow normal attention
rules. Older Helpers omit the field; older Engines ignore the extra JSON and
never see the new frame. Foreground probes are armed only for an attached
compatible controller and are cleared when it disconnects, so a detached
Holder sleeps between PTY, lifecycle, and attach events.

The protocol includes:

```text
Hello
HelloAck
Launch
Attach
FullSnapshot
Grid
Scroll
Modes
Input
Mouse
Resize
Ping
Pong
ProcessExit
ForegroundProcess
ImageRequest
ImageResponse
Signal
AcquireControl
ControlGranted
ControlRevoked
ReleaseControl
Error
```

All frames have hard size limits. Authentication tokens are redacted from Debug
output and cleared on drop. Encoders and decoders validate terminal dimensions,
total cell counts, cursor positions, row indices, and exact row widths before
allocation or state mutation.

The receiver rejects incompatible protocol majors, missing required
capabilities, incorrect Build IDs, wrong session incarnations, oversized frames,
and stale controller epochs. Unknown optional fields may be ignored; unknown
required capabilities fail closed. Protocol stdin is never reinterpreted as raw
terminal input after an error.

## Security and durability

The implementation must preserve these invariants:

- verify artifact length, SHA-256, Build ID, protocol, and required capabilities
  before activation;
- never overwrite a live Helper version;
- never follow an untrusted cache/state symlink;
- never log credentials, authentication responses, complete environments,
  Agent prompts, or unredacted protocol payloads;
- keep Helper frames separate from OpenSSH authentication UI;
- bind session attachment to owner-only state and authenticated bearer material;
- clean up only resources created by the failing operation;
- execute Agent arguments structurally, not through shell interpolation;
- request no elevation or host-wide configuration.

## Performance requirements

Correctness precedes performance. Among designs that preserve the invariants,
Diri prefers lower latency, CPU usage, memory use, copies, wakeups, and idle
work. A supervisor, fan-out mechanism, lock, cache, or background poller requires
measurement evidence.

Release builds must satisfy the local Helper/UDS gates:

```text
FullSnapshot p90          <= 100 ms
input-to-PTY p95          <= 10 ms
output-to-diff p90        <= 8 ms
loopback interaction p50 <= 75 ms
loopback interaction p90 <= 150 ms
```

The 2026-08-11 local release sample measured:

```text
FullSnapshot p90          0 us
input-to-PTY p95          138 us
output-to-diff p90        13 us
loopback interaction p50 76 us
loopback interaction p90 99 us
```

Measured values are printed in CI so regressions are visible rather than hidden
behind pass/fail status.

The Engine integration regression also pauses a disposable remote Holder for
800 ms during a history read. Local Hello, input forwarding (including the
desktop binary attach channel), and screen reads must complete within 400 ms,
before the history response arrives. The test verifies the input reaches the
same remote Agent after the pause. This checks Engine contention separately
from the Helper/UDS gates and does not claim to measure real WAN latency.

## Desktop integration

The Engine's local binary attachment hub encodes each publication once and
shares it among bounded per-client output queues. Its existing one pump per
Session owns nonblocking writes; the existing connection thread handles input
with a readiness wait and preserves partial frame headers/bodies. No writer
worker, remote attachment, or Helper protocol change is added. PTY draining
remains independent of every local client.

Ordinary queued frames retain at most 1 MiB and 64 frame references per sink.
One larger valid frame (up to the existing 64 MiB protocol payload limit) may be
queued with 64 bytes of mode/control overhead. Already-written prefixes still
count toward retained allocation until their complete frame is released. The
pump services each sink for at most 256 KiB or 1 ms per turn. While bytes remain
pending it waits for socket writability, bounded to 1 ms so new grid activity and
shutdown remain responsive. Publication coalescing retains dirty state while
queued bytes continue draining; it cannot suspend output behind its 8 ms timer.
Empty queues use the existing GridWake sleep. No locks are held during poll.
A sink that exceeds its bound or makes no write progress for two seconds closes;
the client reconnects and receives a FullSnapshot. Partial frames are never
spliced with a replacement. Queueing seeds moves all socket I/O outside the
Registry lock; pongs use the same ordered writer.

The deterministic local regression stalls one client with a 1 KiB socket send
buffer while another receives 40 interactive redraws. It requires active-reader
p90 below 150 ms, validates fragmented input, and reconnects to a FullSnapshot
with the same process identity. Queue tests verify exact partial-frame bytes,
retained-byte bounds, overflow closure and the no-progress timeout. These are
Engine-local tests, separate from the Helper/UDS and real SSH release gates.
A second real-PTY regression streams 120 dense colored frames into both 80×24
and 160×50 receive-only previews with an 8 KiB socket send buffer. The producer
and Engine must reach the final frame, and the drained preview must remain
connected and show progress throughout the run. This catches artificial write
retry delays that otherwise overflow a healthy reader on large grids.


### Receive-only desktop previews

A separate Engine-local first-line handshake, `{"preview":"SESSION","version":1}`,
observes the Engine's existing terminal mirror. The strict request rejects mixed
attach/preview fields and unsupported versions before normal attach dispatch.
A matching versioned acknowledgement precedes the existing binary full grid,
modes, and pushed diff frames. There is no fallback to a normal attachment.

At most 16 preview subscriptions are admitted per Engine, shared between single-session and multiplexed connections. They share the bounded
publisher above and do not count as governor visibility. Opening a preview does
not wake, mark seen, persist, trigger the PR monitor, or refresh activity clocks.
Input, mouse, resize, and scroll frames close the preview before session lookup;
only Ping/Pong is accepted. Observing a remote mirror never opens another Helper
channel or changes its controller lease. The deferred multiple-observer feature
of the Remote Helper protocol remains deferred.

A second strict, versioned local handshake,
`{"preview_set":true,"version":1}`, carries a changing bounded membership on one
receive-only connection. Each member has a session ID and generation; remove and
re-add requires a fresh generation and full seed. The client coalesces desired
membership through a latest-value channel, filters stale generations, and keeps
its decoded event queue at capacity one. A missing or admission-limited member
gets an individual unavailable event. Connection loss requires reseeding every
remaining member. The maximum request contains 64 unique IDs; it does not raise
the shared Engine admission limit.

The existing per-session AttachHub publisher remains the only diff owner. Its
encoded frame allocations are shared with multiplexed sinks; the multiplexed
connection has one membership reader and one socket writer, with no additional
parser, polling publisher, remote channel, or controller. Its queue retains at
most 8 MiB and 512 frame/header references, plus a separate bounded control
reserve. One protocol-valid oversized full seed may occupy the empty queue;
its full allocation stays counted through partial writes. Overflow or a stalled
writer closes the connection instead of splicing or discarding terminal patches.
These queue sizes are subject to the same capacity measurements as the admission
limit.

The Registry grants a borrow of one Session incarnation. Attach input holds
that borrow while writing to the Holder. A mutable reconnect or removal waits
for outstanding borrows before the session ID can name a new run. A slow
write therefore leaves the Registry available to unrelated sessions.

Each run also serializes seed capture, queue admission and publisher registration
with the publisher's grid and recipient capture. This replaces the former
Registry-wide sequencing boundary and keeps the grid walk outside Registry.
Preview admission still holds Registry across the shared preview-count check
and registration. If the queue lacks capacity, admission releases both locks
and retries with a fresh seed. Admission has a two-second bound for a complete membership update, and
connection closure cancels it. Socket I/O takes place outside Registry and queue
locks. Empty writers sleep until a publication or cancellation, with no idle
timer. Tests cover fresh seeds after capacity waits, retained partial-frame
allocation, continuous large-grid progress, stale-generation rejection, and
closing a backpressured receiver.

The Rust client exposes `SessionPreview` with decoded receive-only chunks, a
capacity-one queue, and cancellation on close/drop. Previews create no idle
keepalive timer or deadline; local socket EOF reports peer closure. Backpressure never discards
patches: a slow server queue closes and the caller must explicitly reconnect to
a new full seed. Session exit and Engine-observed remote connection state are projected through
the control stream. A preview socket itself is not proof the remote process is
currently reachable; absent or unknown connection state means last received. UI consumers subscribe only while their cards are visible
and render every grid at its existing dimensions without resizing the PTY.

Private-socket tests verify pushed updates without a desktop attach, the 16-client
limit, rejected mutation and mixed handshakes, unchanged stopped process identity,
geometry/hibernation/last-seen state, and prompt client cancellation with a full
queue. These local observation checks do not replace real SSH release gates.


### Remote connection facts and fatal transport failures

`SessionRecord.remoteConnection` is an optional Engine observation with a state
and `since` transition timestamp. It moves from Connecting to Connected only
after a validated FullSnapshot; an open SSH pipe or HelloAck is insufficient.
Bridge EOF/recoverable errors publish Reconnecting immediately and retain the
last grid, PID and incarnation. A new validated snapshot restores Connected.
Silent sessions remain connected without an added heartbeat or output timer.
Unknown future values decode as Unknown; absence is never treated as Connected.
Engine restart clears persisted connection observations before Holder adoption.
The existing session state-version/event path publishes transitions only; the
timestamp describes when the transition was observed, not last-output age.

A fatal protocol failure or uncertain write permanently closes that Engine
client, clears queued input/resize, and publishes Failed plus Unknown Agent
status. It preserves the last grid and identity but does not invent an exit code
or complete `wait --until exited`. Subsequent writes return structured
`remote_transport_failed`; ordinary status signals cannot revive that failed
reducer. Only an actual ProcessExit can establish Agent exit, including code126.
Explicit kill still uses the existing management RPC; automatic replay or a
second Holder controller is never introduced. A failed resident `session.resume`
returns the structured error instead of falsely succeeding as a live no-op.
`session.reconnect` is the explicit recovery boundary for a failed resident
remote transport. It reserves the session identity against concurrent lifecycle
operations and inspects the same Holder outside Registry, with a 15-second
deadline. The inspection must match the session ID, incarnation, Helper build,
and last known Agent PID. An actual exited inspection records that exit without
reattaching or inventing a replacement Agent.

### Remote process birth identity (protocol minor 10)

`process-identity-v1` is additive to the existing Helper and Holder capability
sets. The Holder captures optional platform-native child identity from the owned
PTY before exit observation/reaping, persists it in schema-1 state, and exposes
it in the existing HelloAck for clients speaking minor 10 or later. It never
adopts the process currently using a stored numeric PID. Missing identity in old
state/Holder responses remains unsupported for identity-dependent operations.

Lease-free `inspect` verifies the captured identity on the remote host before
and after reading facts, rechecks authentication, incarnation, Holder build/PID,
child identity and the ownership lock, and returns the optional verified birth
only for a still-running matching child. Failed verification discards the facts
and returns a structured `process_identity_unavailable` failure; it never infers
Agent exit. `list` remains a listing of persisted facts and does not project a
verified live identity. This adds no observer, terminal frame, polling or SSH
execution in the client. A HelloAck birth is captured origin metadata, not an
independent liveness assertion; mode/grid readiness still uses the existing
validated snapshot boundary. Foreground identifiers remain process-group IDs.

### Identity-safe explicit stop (protocol minor 12)

`stop-session-v1` adds StopSession (frame 47) to the existing authenticated
controller channel. Explicit `kill` may revoke the previous controller, validates
captured birth/build/incarnation again in HelloAck, and asks the Holder owner loop
to stop. Only the unreaped owned child may receive TERM, followed after 500 ms by
KILL if needed. The timer exists only while a stop is active. New attaches cannot
replace a stopping controller. The Holder persists actual exit facts and drained
PTY tail before releasing ownership; it gives queued final frames a bounded
500 ms drain before closing. No management process signals a numeric Agent or
Holder PID. Missing capabilities fail closed; no raw-signal fallback is allowed.

The management request releases the launch lock while waiting, so the Holder's
existing checkpoint worker can publish exit facts. A five-second request bound
includes lock acquisition and protocol reads. Success requires a recorded exit
and released ownership for the same authenticated incarnation/build/birth;
EOF, signal acceptance, timeout, and lock loss are never invented exit facts.
Pending/unavailable outcomes are structured failures and never replay uncertain
input. Already-recorded exits with no owner remain idempotent successes.

A controller Signal is rejected after the Holder has reaped its child, including
the interval where trailing PTY output still delays the final ProcessExit
publication. The exit-watcher ownership boundary is authoritative here; a
presentation state that still says Running does not protect a reusable PGID.

Remote `inspect` treats a missing Holder ownership lock as an unavailable owner,
not as evidence that the Agent exited. If the last persisted fact is Running,
it returns nonzero with the additive JSON management error
`{"error":"holder_unavailable"}` and leaves that state untouched. New Engines
preserve this category as NotConnected; older Engines already reject a nonzero
RPC. Only a recorded exit remains a successful exited inspection. Lock loss does
not authorize signaling a reusable numeric PID, fabricating an exit, or completing
`wait --until exited`. This cold management check creates no attachment or lease.

For a running Agent, recovery retains the existing Session, mirror, process ID,
output offsets, and incarnation. A replacement pump joins the failed pump outside
Registry, discards all previous pending/uncertain input and resize operations,
and requests the existing single-controller attachment. HelloAck must again
match build/incarnation/PID and advance the previous controller epoch; only a
validated FullSnapshot restores Connected. A race where the Agent exits between
inspection and attachment records the genuine exit. Input after exit is rejected
instead of accumulating in a disconnected transport queue.

The result includes the latest SessionRecord, whether recovery started, and
whether previous input delivery was uncertain and discarded. That flag never
means the input was confirmed. Connected or already reconnecting sessions return
their current state without creating another attachment. Missing Engine owners
return `remote_owner_unavailable`; reconnect does not silently invoke Agent
resume/relaunch or replace a persisted session. The Rust client and CLI expose
the same operation (`dirijor session reconnect ID [--json]`).

Deterministic fake-SSH fixtures preserve one live child across bridge loss and
validated reconnect, reject a fatal protocol frame without declaring that child
dead, and distinguish its genuine exit126. Separate tests cover permanent write
rejection/queue clearing, status reduction, restart clearing, and forward-compatible
state decoding. These fixtures do not replace actual-host SSH release gates.


While the desktop terminal is scrolled back, its renderer retains one local
screen snapshot and preserves already fetched rows in its bounded 512-row
history cache. This keeps Agent redraws and overlapping history replies from
replacing text under the reader. The live grid continues receiving every
update. Returning to live or entering the alternate screen releases the reading
view; the next scroll fetches fresh history. This is client presentation state,
not another terminal parser, Holder snapshot, or protocol change.

The desktop app initializes a newly added SSH host immediately and displays the
bootstrap state. The Engine returns only sanitized facts such as Build ID,
protocol version, cwd, shell, and persistence level. It does not expose the full
remote environment or authentication data to the UI.

The host editor supports environment reinstallation. Progress indicators use a
shared reduced-motion-aware component. Successful completion is transient;
failure remains visible with a retry action.

Working-tree inspection follows the session's execution location. Local paths
are inspected locally. Remote paths use a fixed no-PTY SSH script with cwd and
comparison values sent separately. Response markers isolate login-shell noise.
A non-Git directory or a host without Git is a compatible unavailable state,
not a recurring UI error.

The Engine's `Hello` includes an explicit Rust daemon identity and executable
hash. The app and client reject missing, old, or unknown daemon identities. A
confirmed Rust Engine whose hash differs from the bundled executable is upgraded
without abandoning live Holder/Agent state, ensuring subsequent remote actions
use the current Helper catalog.

An inherited `DIRIJOR_SOCKET` equal to the app's ordinary socket does not bypass
this startup verification: Agents launched by Diri inherit that path, and an
app started from their environment must still refresh an outdated Engine.
Only a different, explicitly supplied socket skips app-owned supervision.

The Engine preserves the validated stop response through RemoteSessionClient and
both terminate paths. It rejects Helpers older than minor 12 and responses with
a different session/build/incarnation or ambiguous exit fields. Controller
revocation can prevent the old attach from receiving ProcessExit, so its missing
event is never replaced with a synthetic SIGKILL. A cleanup failure can preserve
only an already-observed exit.

## Tailscale, iPhone Companion, and `diri-node`

These features are separate from Remote Holder transport:

- Tailscale may provide network reachability, but Diri does not configure it and
  remote sessions do not depend on it;
- `diri-node` is an optional, explicitly configured enhanced mode and is not a
  bootstrap dependency;
- the old iPhone companion path is not part of the Rust remote architecture and
  its obsolete UI entry points are removed;
- the phone gateway below is a separate client feature, not a new Remote
  Holder capability or a dependency of SSH sessions.

### Phone gateway and workspace creation (September 2026)

The Mac app embeds `diri-web` as an opt-in Settings → Phone access service.
The SwiftUI iPhone client uses authenticated HTTP JSON and SSE through this
gateway. The local Rust Engine remains authoritative for sessions, host
catalog, installed-agent discovery, folder browsing, worktrees and input.
Phone access never attaches directly to a Holder, so it does not introduce a
second controller lease or read-only observer protocol.

Slow spawn/bootstrap/folder/diff RPCs and remote agent scans run outside the
control connection's read loop, with at most 32 background requests per Engine.
Excess requests fail with `busy` before dispatch. This preserves Hello, screen
reads and input while a first prompt or SSH operation is pending; it adds no
Holder threads, supervisor or terminal hot-path fan-out. A socket regression
test requires Hello to overtake a deliberately slow Git worktree spawn.

The app binds only the connected Tailscale IPv4 address reported by the local
Tailscale client, never a wildcard, LAN, or public interface. Tailscale provides
encrypted transport; Diri does not install, configure or alter it. An additional
256-bit bearer token is minted in memory for each enable. Its QR is generated
locally (`qrcode`, with default features disabled); no pairing secret goes to
an image service, log, or preferences file. The iPhone stores its credential
in Keychain and refuses HTTP redirects. Anyone with this credential and
tailnet reachability can control all sessions exposed by that Engine.

Tailnet admission (October 2026, off by default, Settings → Phone access →
*Identify devices with Tailscale*; `diri-web --admit tailnet` standalone)
replaces the shared credential with per-connection identity. The gateway asks
the host's own `tailscaled` LocalAPI (Unix socket, the standalone macOS app's
loopback port, or the `tailscale` CLI) who the peer is, and admits only the
owner's untagged devices that were paired with a single-use, ten-minute code
and are still in the owner-only device list. Each device is revoked on its
own; revocation closes its live streams. An unreachable LocalAPI fails closed
with `tailnet_identity_unavailable` and never falls back to the token. No
`tsnet` is bundled and Tailscale is never configured. Design, threat model
and later phases: `docs/remote-access.md`.

Turning access off aborts the listener and all accepted HTTP/SSE connections.
Re-enabling rotates the credential. The gateway lives only as long as the Mac
app; disabling it does not kill sessions. On macOS an app-lifetime `caffeinate`
child prevents idle sleep while enabled, but cannot promise connectivity after
closing the lid, explicit sleep, loss of power or a network outage. No service
or login item is installed by phone setup. Phone distribution/signing and
Tailscale enrollment remain external setup requirements. Push notifications,
shared users, unattended gateway startup, and rich terminal rendering are
not included in this feature.

Setup guides users through Mac readiness, iPhone Tailscale sign-in and QR
pairing. The Mac performs a read-only, bounded status check and distinguishes
missing installation, sign-in, administrator approval, disconnection and an
eligible private IPv4 address. Install/open links hand off to Tailscale; Diri
does not approve permissions, change routes, enroll devices or handle account
credentials. The iPhone verifies authenticated gateway access after scanning;
its checklist alone never claims verified connectivity. Release preparation,
owner signing requirements and physical-device gates are in
`../ios/TESTFLIGHT.md`; unsigned archives do not satisfy distribution gates.

`host.list` is a read-only Engine catalog projection (id, name, defaultCwd),
excluding SSH/node credentials. `/api/agents?host=…` and
`/api/directories?host=…&path=…` use existing Engine discovery/browse operations.
`session.spawn.worktreeBase` is additive: absent retains HEAD behavior; the
phone explicitly selects `main` for a separate workspace. Git resolves and
pins that ref on the selected host; missing refs fail, without silently using
HEAD. No fetch, pull, checkout/reset of the original tree, or remote repository
clone is performed. Branch names and framed fields are validated; Git receives
argv values, not caller-generated shell code.

Remote worktree creation is Engine-owned workspace policy using the existing
bounded `RemoteManager::run_fixed_script` SSH seam, independent of Helper
versions. The fixed script receives validated cwd/branch/base/slug fields over
stdin and emits a bounded marker-framed canonical path. The resulting session
records its remote host, worktree path and branch, and launches via the existing
verified Helper. No workspace orchestration is added to `diri-remote`. A failed
or interrupted launch may leave the new worktree for recovery; do not delete
user data or automatically retry an ambiguous mutation.

Acceptance: authenticated catalog/browse/spawn contract tests, main-versus-HEAD
worktree tests (local and remote script), hostile field rejection, gateway
revocation tests and iOS build/tests. Real-device camera pairing and a cellular
round trip through Tailscale require a signed device build and an enrolled
phone; they must be checked before claiming a distributable phone release.

## Verification and release gates

Deterministic tests use fake SSH executables, fixture homes, Unix sockets, and
spawned test PTYs rather than a developer's personal remote host. Regression
coverage includes:

- noisy shell startup and environment capture timeout/failure;
- supported and unsupported platform parsing;
- concurrent and interrupted bootstrap;
- upload, launch, and attach channel interruption;
- corrupt artifacts and build/protocol/capability mismatch;
- cache symlink rejection and owner-only permissions;
- detach/reconnect with unchanged process identity and incarnation;
- terminal snapshot restoration and continued input;
- slow-attach recovery from stale diffs;
- controller lease revocation and stale writes;
- normal exit, signal exit, and Holder failure;
- directory pagination/bounds and canonical navigation;
- all three persistence outcomes;
- complete `list`, `inspect`, `kill`, and `gc` lifecycle behavior.

CI builds and executes the exact Helper artifact natively on Linux x86_64,
Linux aarch64, and macOS arm64. It also runs a disposable, ordinary-user
OpenSSH detach/reconnect soak. These are mandatory release gates and do not use
Rosetta or a developer's real SSH host.

The acceptance suite validates release-mode UDS performance, a 23 MiB slow-
attach recovery case, transient user-supervisor behavior, and an actual Holder
PTY's `isatty`, canonical editing, resize, and `SIGWINCH` behavior. The real SSH
soak verifies bootstrap, login-shell handling, persistence probing, Bridge
disconnection, explicit ControlMaster teardown, same-PID/same-incarnation
reconnection, snapshot restoration, continued input, and cleanup. A separate
PAM/logind endpoint with logout process cleanup enabled verifies that such a
host is classified as non-persistent rather than receiving a false detach
guarantee.

An optional manual soak uses:

```bash
DIRI_REMOTE_SSH_TARGET=user@disposable-host \
DIRI_REMOTE_SOAK_SECONDS=180 \
scripts/remote-ssh-soak.sh
```

Optional variables are `DIRI_REMOTE_HELPER_PATH`,
`DIRI_REMOTE_SSH_EXECUTABLE`, and `DIRI_REMOTE_CWD`. The test prints its unique
session ID and performs authenticated cleanup on success, assertion failure, and
panic unwind.

## Completion record

The completed refactor includes all of the following:

- removal of the Rust SSH PTY + `tmux` transport and every fallback;
- a Rust-owned, versioned Helper catalog for all supported targets;
- authenticated, bounded, capability-negotiated `remote_pty` frames;
- shared PTY and terminal-state crates used by Engine and Helper;
- one independent Holder, UDS, PTY, and process guard per session;
- nonblocking PTY drain, bounded output/scrollback, snapshot recovery, and
  controller-epoch revocation;
- remote spawn, reconnect, daemon-restart adoption, Agent resume, exit
  attribution, and authenticated attachment in the Engine;
- host initialization, exact-version environment reinstall, and automatic
  Helper synchronization after updates;
- account/cwd environment capture and structured `argv`/`cwd`/environment
  execution;
- bounded remote directory selection and host-aware project identity;
- target-aware local/remote Agent discovery, manual executable binding, and
  shared availability-filtered quick-create surfaces;
- location-aware working-tree inspection with non-Git compatibility;
- explicit persistence probing with no privilege escalation;
- native artifacts and release gates for Linux x86_64, Linux aarch64, and
  macOS arm64;
- performance, slow-client, lifecycle, bootstrap, protocol, security, and real
  OpenSSH soak coverage.

The completed acceptance scenario is:

```text
1. Start an interactive Agent on a supported remote host.
2. Disconnect the network for several minutes.
3. Reconnect to the same session incarnation.
4. Restore the authoritative terminal screen.
5. Continue interacting with the same Agent process.
```

## Conversation title authority

The local Engine separates terminal presentation titles from native conversation
names. `SessionRecord.titleSource` additively assigns value `5` to `TerminalTitle`;
existing values retain their meaning and older readers decode new values as
unknown. A terminal title is provisional and may follow later OSC updates.
Confirmed native names take precedence; manual and Diri-assigned names remain
authoritative. A stored first-prompt preview cannot replace a real name.

Live prompt capture only fills an unnamed record (placeholder or unknown).
After adoption or resume, the first input observed by a new Engine Session can
be a follow-up, so it must not replace an established first-prompt title. An
identity-bound provider read may repair that fallback to the conversation's
actual first prompt. Subsequent live folds preserve the repaired value across
list/inspect responses, update events and persistence.

Codex activity, pending-name labels and unnamed placeholders are excluded from
conversation names, and a matching cwd suffix and activity spinner are removed.
The Engine repairs previously persisted transient Agent titles on load. Local
native names still come from the exact profile and thread identity; remote
sessions use the existing terminal output and captured-prompt path. No remote
store reads, thread-ID discovery, Helper behavior or protocol changes are added.

## Terminal notification ingestion

The local Engine optionally extracts bounded OSC 9, OSC 777 and textual OSC 99
notifications from the existing live raw-output stream. It emits a local
`session.notification` event; the app owns notification history, read state,
macOS delivery and navigation. Notifications do not change execution status.
The Holder does not enable notification extraction, store notification objects,
run hooks, or interpret actions. No Helper protocol or capability changes are
required. Replayed output must not redeliver notifications. Alerts produced
while the Engine is disconnected are not recovered from replay; reliable
offline notification delivery remains an independent enhancement.

The same scanner relays OSC 52 clipboard writes as a local `session.clipboard`
event, which the app writes to the system clipboard. This is how a program on a
remote host copies (Codex, for one, switches to OSC 52 when it detects SSH, and
selects with the mouse in its alternate screen, so a local drag never happens).
Only writes are relayed: clipboard reads and clears are ignored, one write is
bounded to 1 MiB of base64, replayed output never rewrites the clipboard, and
the app drops a write that arrives more than a few seconds late. The Holder is
unchanged; no Helper protocol or capability changes are required.

The local Rust Engine persists causal attention identities and native-source
receipts in a per-session SQLite journal. Adoption retains the journal namespace;
a newly launched process creates a new namespace. The app consumes the additive
`SessionRecord.attentionState` snapshot and owns its own durable inbox/interruption
receipts. No journal, hook adapter or notification policy runs in the Holder, and
no Helper protocol or required capability changes. The corresponding release
gates include redraw/replay deduplication, restart/adoption identity, cancellation
and receipt survival after history pruning; see `docs/notification-architecture-review.md`.

## Deferred enhancements

The following are independent product enhancements, not unfinished remote
refactor work:

- remote Claude hooks and Codex notifications;
- offline structured Agent-event buffering;
- remote conversation/thread identifiers;
- MCP forwarding;
- artifact, port, and resource discovery;
- cross-host handoff and checkpoint migration;
- cross-host or post-reboot process recovery;
- multiple read-only observers;
- remote secret-input (password prompt) reporting; see "Secret input
  awareness" below;
- deeper, explicitly configured `diri-node` integration.

Adding any of these requires an explicit proposal update. They must not enlarge
the Helper into a second Engine or weaken the current security and lifecycle
boundaries.

## Non-goals

The current architecture does not attempt to:

- replace SSH as the transport and authentication layer;
- build a complete remote Diri daemon;
- preserve Swift compatibility;
- keep a process alive across a remote machine reboot by default;
- implement a general-purpose terminal multiplexer;
- require `diri-node`;
- move the local state Engine to the remote host;
- install packages, services, or privileged host configuration;
- support Intel macOS or Rosetta for Remote Helper execution.

## Core principle

> The remote host keeps only state that cannot remain local: the PTY, Agent
> process, and current terminal screen. Session orchestration and product logic
> remain in the local Rust Engine.

## Bounded local Holder exit-marker continuation

The local Holder's version-1 exit envelope has a reason plus optional signed
32-bit code/signal fields. The Engine retains at most its fixed prefix plus the
base64 representation of 128 JSON bytes while waiting for BEL. This includes
existing compact Rust/Swift encodings and both integer extremes. Longer or
malformed envelopes are passed to terminal parsing byte-for-byte in their
original order; they neither invent exit facts nor discard output. Oversized
input allocations are released after draining. Legitimate markers remain valid
across every chunk boundary. This bounds the pending exit-marker bytes that an
exact durable checkpoint must preserve at its raw-log offset.

## On-demand process facts: account lookup boundary

Process facts use the captured native child identity on the owning host. Native
executable, working-directory and real/effective UID observations are bracketed
by matching birth identities; account records correspond to the observed
effective UID. They contain no argv or environment and do not infer a PID from
the PTY foreground PGID. Unsupported, unreadable and timed-out fields remain
explicitly unavailable.

Account database calls may block in directory services. The existing Rust
`diri-holder` and `diri-remote` binaries therefore have a narrow one-shot
`--account-facts <uid>` mode, implemented in shared `diri-pty`. The local mode
runs before detachment or manager logic. It owns no PTY, socket, lease or service.
Its parent clears the worker environment, bounds the reply to 8 KiB, defaults to
a 250 ms deadline (one-second ceiling for an explicitly supplied caller deadline),
and kills timed-out workers. Admission allows at most four workers per caller
process and retains each permit until that worker is reaped. A killed child that
is not yet reapable transfers to an on-demand reaper rather than extending the
caller deadline. Failed cleanup-thread creation retains the child and permit in
a bounded tracked queue, retried on the next request; no idle poller is added.
The worker is one directly spawned Rust process, not a shell or process tree.
No lookup runs in a Holder owner loop. The Engine additionally caps whole
inspections at four; this is not a host-wide cross-process worker limit.

`session.process_info` and `dirijor session process ID [--json]` expose these
observations on demand. The Engine captures a session handle under Registry,
then releases Registry before native or remote work, and checks the same handle
and host again before returning. At most four requests run concurrently. One
one-second deadline spans connection, bounded stat replies, native/account
observations and identity verification; the account phase is additionally capped
at 250 ms. The local stat reader uses nonblocking I/O and a 16 KiB reply limit;
partial replies do not renew the deadline, and peer closure drains queued bytes.

Local held sessions retain the owned-child birth and log epoch captured during
launch/adoption. Both stat observations must match that binding; old Holders or
missing captured identity return unsupported, never lazy PID adoption. Remote
protocol minor 13 advertises `process-facts-v1` on the existing authenticated
Helper `inspect` command. The Helper brackets observations with actual-host
birth checks and authenticated state/incarnation/build/owner-lock verification.
Old Helpers omit optional facts and fail closed for the stronger operation.
Ordinary inspect/list requests do not collect these facts. There is no new frame,
controller attach, observer, wake, activity update, or Holder owner-loop lookup.

The result distinguishes child PID, own process-group ID and controlling-terminal
foreground process-group ID. Available-null foreground means the OS reports no
foreground group; it is distinct from unavailable. Observations are identity-bound,
not simultaneous: a live child may change cwd, executable or effective UID between
field reads. Account name/home come from the observed effective UID's native
account record, not environment variables. No command arguments are collected.

## Enhanced keyboard state compatibility (protocol minor 14)

`enhanced-keyboard-v1` is an optional, explicit controller capability. It does
not enable parser negotiation: shipping `HeadlessScreen::new` remains disabled.
Only an explicitly configured capable input owner may use the opt-in parser
constructor. The local Engine is such an owner for local sessions: it builds
their screens with `new_with_keyboard_enhancements`, and the desktop App
attaches with `enhancedKeyboard` and encodes the negotiated flags. A remote
Holder uses the opt-in parser only when its launching Engine asks for it
(`kitty-keyboard-v1`, protocol minor 20, below); the Engine's own mirror of a
remote session keeps the disabled parser, because the Holder is the remote
program's emulator. Five validated flag bits come from the shared parser; there is no
second escape parser. Direct set, query, push/pop and screen swaps share the
same bounded stack state.

New Engines request the capability only from exact installed Helpers with
minor 14 or newer and require its acknowledgement. Input modes remain staged
with the matching snapshot/delta sequence and committed only after grid
validation. A legacy connection receives the exact prior InputModes JSON
object. An enhanced connection may receive the optional five-bit flags, or
`keyboard: null` when an enhanced-capable parser lost state during old cache
recovery. Null is rejected on an unnegotiated connection. Supported, authenticated
pre-14 Holders retain the legacy input contract; arbitrary omitted capability
fields are not evidence that a new owner is legacy-only.

An old controller cannot attach when enhanced flags are active or enhanced
state is unknown; rejection precedes controller-epoch mutation. A later mode
activation closes only its bridge, preserving the Holder/Agent. Input is checked
against current authoritative state before PTY admission. Even a capable client
cannot send input while enhanced state is unknown. A capable read connection
may show the retained grid until validated state becomes available.

Local `AttachRequest.enhancedKeyboard` and client `AttachmentOptions` default
to false and omit the false wire field. Opted-in consumers receive the version-2
Modes tail when flags are known; old consumers retain exact version-1 bytes.
Read-only previews remain version 1 because they never encode input. The Engine
encodes at most two tiny Modes frames and shares the grid allocation. Local
control admission checks happen before wake/visibility changes and input is
checked again before writing. Lost enhanced state is a wholly unknown keyboard
projection, distinct from a known legacy cursor/keypad projection.

Visible-grid cache version 6 is required for known enhancement state, including
known zero. It includes both bounded active/inactive keyboard stacks (at most
4,096 entries each; at most 8,198 encoded bytes), with version, length, bit and
current/top consistency validation before allocation. Older cache versions
remain unknown for enhancements. A disabled parser rejects a cache containing
nonzero flags on either screen rather than enabling negotiation. Cache flags
and snapshot stacks must agree before writing; missing or malformed v6 state
uses the existing cache-miss recovery. Whole-parser parking must retain the
wrapper's knowledge bit as well as the parser's exact flags/stacks.

## Terminal reset (protocol minor 15)

Protocol minor 15 adds optional `terminal-reset-v1`. A reset is an emulator
mutation owned by the Holder: it rebuilds the shared `HeadlessScreen` at the
current dimensions and never sends `ESC c`, `clear` or any other bytes to the
child. The PTY, process tree, session incarnation, controller lease and raw
output log are untouched.

Local held sessions reset through their pump: `session.reset_terminal` queues
the request, the pump applies it between log chunks, when every consumed byte
has been fed, and immediately persists a checkpoint at that exact offset with
any partial exit-marker bytes. That checkpoint is the durable replay boundary:
a replacement Engine seeds from it and replays only bytes written after it, so
pre-reset output never returns. The local reset generation forces the next
publication to attached clients to be a full grid. Direct PTY sessions and
completed records refuse; acceptance means queued, not applied.

The Engine requests the capability only from Helpers at or above minor 15 and
fails closed if the acknowledgement omits it. `TerminalReset` carries the
current controller epoch and expected incarnation; a stale epoch, a wrong
incarnation or a controller that did not negotiate the capability is refused
with no state change. Acceptance means the reset is queued, not that it
completed. Unlike `Resize`, a reset is never coalesced or retained for
reconnect: a partially written request is an uncertain effect and the Engine
must not retry it or replace a live Holder to force it.

On acceptance the Holder first publishes any parsed-but-unpublished output
bytes, then resets the screen, advances a per-incarnation reset generation
and the snapshot sequence, and queues an authoritative `FullSnapshot`. For a
capable controller every `FullSnapshot` (reset, reconnect seed or slow-client
reseed) is preceded by `TerminalResetState` with the same sequence: the
incarnation, the reset generation and the raw output offset at the last
reset. The Engine stages that boundary and admits only the matching modes and
snapshot before anything else; a snapshot without its boundary, a boundary
whose sequence differs from its snapshot, a regressing generation or another
incarnation is fatal for the connection. A changed generation resets the
Engine's local status screen, invalidates in-flight scrollback reads so
pre-reset history cannot return, and forces the next publication to the
attached client to be a full grid rather than a diff against pre-reset cells.
Old Holders never receive the request or the boundary and report unsupported.

Not included: desktop invalidation of retained reading views, selections and
Find captures by reset generation; a reset currently reaches them the same way
a program clearing its own screen does. That remains open work.

## Inline images (protocol minor 16)

Protocol minor 16 adds optional `inline-images-v1`: remote programs can show
Kitty graphics (`APC G`, direct transmission) and iTerm2 `OSC 1337 File`
images exactly as local ones do. Snapshot, Diff and the grid codec are
unchanged. The Holder runs the same `diri-terminal-state` interception as the
local Engine: each placement becomes blank cells carrying a `diri-image:`
anchor link (terminal-annotations metadata), so images scroll, erase and leave
history with their rows, and the pixels sit in the Holder's per-terminal store.
That store is memory only, 32 MiB per Holder with oldest-first eviction, and
costs nothing until a program sends an image; it is never written to disk and
does not survive the Holder. A reset rebuilds it empty, and new keys carry a
fresh per-store nonce.

Support is advertised to remote programs only by a Holder that has it. Such a
Holder answers exactly the image-support probes, and only those: Kitty graphics
responses, `OSC 1337 ReportCellSize`, `CSI 14 t`, `CSI 16 t` and primary device
attributes (`?62;22c`, which kitten's probe waits on), and it sets the PTY's
`ws_xpixel`/`ws_ypixel` from its cell size. The Engine still answers `OSC 7501`
queries. Every other reply stays unanswered, as before, and the Holder keeps
no queue of unanswered replies. A Holder from before minor 16 neither intercepts
nor answers, so its programs see no support and keep working unchanged. Minor
19 (`query-replies-v1`, below) revises this: such a Holder answers every query.

Local sessions answer more than this: XTVERSION, XTGETTCAP, DECRQSS, the kitty
keyboard query, OSC 4/10/11/12 color queries from the App's palette
(`terminal.configure`), `CSI ? 996 n` and DECSET 2031/2048 reports. That is
opt-in on the shared screen (`with_host_replies`). A minor 16 Holder does not
opt in, so its programs get none of these replies and no OSC 4 color rewrite on
the wire; a `query-replies-v1` Holder does (below). The shared emulator's state fixes (DECSTR, erase-in-line at a pending
wrap, RIS clearing the title, modes 47 and 1047) reach Holders as ordinary
emulator behavior with no protocol change.

Pixels are read on demand. `ImageRequest` (kind 50, JSON) names an anchor
key and a byte offset. `ImageResponse` (kind 51) carries a length-prefixed JSON
header and up to 256 KiB of raw bytes, or no image for an unknown or evicted
key. The decoder rejects a response over 260 KiB from its header alone, before
buffering the body, as well as a chunk that overruns its total, a total above
the 24 MiB image limit, and a miss that carries bytes. A request with a zero
id, an invalid key or an offset past the limit never leaves the Engine. The
Engine asks for one chunk at a time, so a read never puts more than one chunk
ahead of interactive output.

Negotiation is per controller attach. The Engine never requires the
capability. The Holder names it in `HelloAck` only to a controller at minor 16
or above. The Engine records it from each accepted `HelloAck`, clears it on
every reconnect, and before that sends no `ImageRequest`, because an older
Holder closes the Bridge on the unknown frame kind. An unsolicited
`ImageResponse` is fatal for the connection. A Holder refuses `ImageRequest`
from a controller that did not negotiate the capability. It also removes image
anchors from that controller's snapshots, diffs and scrollback, so an older
Engine sees plain blanks instead of links it cannot resolve. A request made
while the controller's outbound queue is over its bound is refused with a
non-fatal `image_unavailable` error; the connection stays up. A slow-client reseed discards queued image bytes like any
other publication, but the stored image stays readable. PTY reads never wait
on a read.

`session.read_image` serves remote sessions through this path, with the
Registry released while the chunk is in flight. Holders built before minor 16
answer `image_not_found`, as they did before.

Not included: Sixel, Kitty file/temp-file/shared-memory transmission,
Unicode placeholders and animation (as for local sessions); a per-client cell
size for remote `ws_xpixel` (the Holder uses the default cell size); and image
survival across Holder restarts.

## Grid resume (protocol minor 17)

Protocol minor 17 adds optional `grid-resume-v1`, so a reconnect after a
transport drop no longer re-sends the whole visible grid. Before this, every
reattach carried a `FullSnapshot`: about 100 KB for a 160x48 screen of colored
text, which took every row of the display through a full replacement (and
cleared a selection over any of them) even when nothing had changed.

The Engine's `Hello` may carry `gridResume`: the controller epoch it was last
granted, the sequence, reset generation and dimensions of its mirror, a random
16-byte key for this attach, and one keyed 64-bit digest per visible row (the
first eight bytes of SHA-256 over a fixed tag, the key, the width, the row's
RLE wire encoding padded to the width as the mirror stores it, and its
annotations). It carries no cell content. A 48-row request adds about 0.9 KB to
`Hello`. Requests over 1,024 rows are not made, which keeps them inside one
control frame. The Engine sends the field only to Holders at minor 17 or newer
and only after it holds a seeded mirror and a granted epoch. A malformed
request fails `Hello` decoding.

The Holder judges the request before the attach takes the lease. It accepts
when the named epoch is the one it granted last (no other controller attached
since), the reset generation is unchanged, and its grid has the same
dimensions. It then answers `HelloAck.gridResume = accepted(baseSequence)` and,
after the usual bounded raw-output replay, queues a `GridDelta` at a new
sequence that carries exactly the rows whose digests differ, with the current
cursor and modes, preceded by its `InputModes`. No `TerminalResetState`
precedes it, because the generation is unchanged. Otherwise it answers
`declined(reason)` (`stale-controller-epoch`, `reset-generation-changed` or
`geometry-changed`) and sends today's boundary and `FullSnapshot`. Either way
the attach increments the controller epoch and revokes any previous attach;
a stale epoch still cannot send input, signals or other controller frames.

Equal digests mean the controller already shows that row, so the resumed grid
matches the Holder's exactly, however many publications were lost in flight.
There is no time window and no buffer: the Holder retains nothing between
attaches and does no work while detached. Its later diffs continue against
its own last publication, as after a snapshot. The per-reconnect cost is one
full-grid read and one SHA-256 pass over the visible rows on each side (about
120 KB at 160x48).

The Engine applies the accepted delta only to the mirror at the offered base
sequence (`GridMirror::apply_resumed_delta`), commits the staged input modes,
reseeds its status screen from the resulting grid as a snapshot would, and
publishes the delta to attached displays as an ordinary diff. An acceptance
for a base it did not offer is fatal for the connection. A delta that does not
apply forces another reconnect. A `FullSnapshot` always supersedes a pending
resume.

An interrupted resume needs no recovery state. If the transport drops before
the `HelloAck` arrives, the Engine still names the previous epoch, which the
Holder now sees as stale, so the next attach reseeds from a snapshot. If it
drops after the `HelloAck` but before the delta, the Engine has recorded the
new epoch and its unchanged mirror, and the next attach resumes again.

Old Helpers keep working unchanged. A Holder before minor 17 never receives
the field. If it did, it would ignore the unknown JSON field and send a
snapshot, and the Engine treats an absent answer exactly like a decline. A
minor-17 Holder ignores the field from a controller below minor 17 and omits
the capability from that controller's `HelloAck`. Live Holders keep their
original Build IDs. Only Holders launched by a minor-17 Helper resume.

Measurements (2026-10-27, Apple Silicon, release build, real Holder and PTY,
160x48 screen of colored text). On reconnect after a forced transport drop, the
downstream seed up to `ControlGranted` dropped from 102,550 to 921 bytes when
the screen was idle, and from 102,845 to 3,397 bytes with a once-per-200 ms
status ticker. Upstream `Hello` grew from 526 to 1,452 bytes. Holder
`Hello`-to-`ControlGranted` over its socket: p50 0.97 ms with a snapshot,
0.57 ms with a resume. Engine first-seed-byte-to-validated-seed: p50 6.1 to
8.2 ms with a snapshot, 1.6 to 3.0 ms with a resume. The loopback reconnect
wall time (about 20 to 60 ms) is dominated by process spawn either way. The
harness is `diri-remote/tests/reconnect_resume.rs` (ignored measurement
tests).

## Terminal styles (protocol minor 18)

Protocol minor 18 adds optional `terminal-styles-v1`: the grid now carries
the cursor shape and blink a program asks for (DECSCUSR, mode 12) and the
underline kind (`4:2` double, `4:3` curly, `4:4` dotted, `4:5` dashed),
underline color (SGR 58/59) and overline (SGR 53) that the shared parser
already kept. The RLE rows, the u16 cell style and the annotation extension
are unchanged:

- The cursor rides grid flag bits 3-4 (block, underline, bar) and bit 5
  (steady). All zero is a blinking block, the cursor Diri always drew, so
  every older encoder already means the default.
- Decorations are a sorted, non-overlapping `styles` span list in the
  existing row annotations (`start`, `end`, `underline`, packed
  `underlineColor`, `overline`). A span exists only where a cell needs one:
  a plain underline stays the `UNDERLINE` style bit alone, and every
  underlined cell keeps that bit, so a renderer without spans draws a single
  underline. Spans have their own per-response budget the size of the link
  budget; past it a span is dropped and its cells keep the bit. A row holds
  at most 512 spans. Invalid, overlapping or empty spans fail decoding.
- SGR 5/6 now reach the existing `BLINK` style bit. The vendored VTE parses
  SGR 53/55, and the vendored alacritty_terminal gains `BLINK` and
  `OVERLINE` cell flags (the cell stays 24 bytes; the compact history stores
  flags as a varint).

Older peers keep working. Negotiation is by capability name, not by minor
order (minor 17 is `grid-resume-v1`): the Engine lists `terminal-styles-v1`
in `Hello.requiredCapabilities` only for a Helper at minor 18 or above,
because an older Holder rejects a capability it does not know. A Holder
rejects the request below minor 18, and otherwise strips spans and cursor
bits from snapshots, deltas and scrollback for every controller that did not
ask, naming the capability in `HelloAck` only to one that did. Annotation
JSON rejects unknown fields, so this keeps older Engines reading. A new Engine attaching to an older live Holder
receives neither and shows the default cursor and single underlines, never
fabricated styles. Locally, `AttachRequest.terminalStyles` and the
`session.read_scrollback_cells` `styles` parameter opt in the same way; the
Engine sends a client that omits them the exact pre-styles bytes, encoding a
second time only for a publication that carries styles while such a sink is
attached. Previews always receive the legacy form.

A cursor-only change (neovim entering insert mode) advances `content_seq`,
and the row fingerprint hashes underline kind, overline and underline color,
so a decoration-only repaint is never withheld by the attach pump. Mode 12
starts from the blinking default, so a DECRQM `?12` query reports the blink
and never turns the cursor steady. Checkpoint restore replays spans and the
cursor style. No Holder task, timer or queue is added.

## Grapheme cluster widths (October 2026)

The shared parser in `diri-terminal-state` measures grapheme clusters, not
codepoints, so the Holder and the local Engine lay out `❤️` (VS16), ZWJ
sequences, skin tones, keycaps and flag pairs as one cell of two columns. The
default widths are those of `Bun.stringWidth` in the Bun release embedded in
Claude Code, from Bun's own generated table
(`vendor/alacritty_terminal/src/term/grapheme_table.rs`); a program that sets
DECSET 2027 gets first-codepoint cluster widths instead, and DECRQM 2027
reports the mode. A cluster's extra codepoints ride the existing grapheme
metadata and the widened base is followed by the existing wide-spacer cell,
so Snapshot, Diff, the grid codec and the protocol minor are unchanged.

This is a Helper build change, not a protocol change. The parser source is
part of the Build ID, so a new Engine uploads a new Helper and new Holders use
the new widths. A live Holder keeps the binary that launched it and its old
codepoint widths until its session restarts; the Engine renders that Holder's
grid as sent. Mode 2027 is parser state: it is not carried in snapshots or
checkpoints, so after a Holder or Engine restart a program sees the default
widths until it sets the mode again.

## Query replies (protocol minor 19)

Protocol minor 19 adds optional `query-replies-v1`. Minors 17 and 18 are
`grid-resume-v1` and `terminal-styles-v1`; every one of these is gated by its
own capability name, not by a minor range.

Before it, a remote program's terminal queries were answered by nobody but
the minor 16 image probes and the Engine's `OSC 7501` reply, so cursor
position (`CSI 6 n`), status (`CSI 5 n`), DA2, DECRQM, `CSI 18 t`, color and
color-scheme queries timed out, and shells, editors and agent CLIs waited on
each timeout. The Engine's `OSC 7501` answer also arrived one WAN round trip
after the Holder's immediate DA1, so the "status query, then DA1" support probe
always read DA1 first and concluded the terminal had no support.

A `query-replies-v1` Holder answers every query from its own emulator, the one
shared `diri-terminal-state` parser, exactly as a local Engine session does:

- **State-dependent replies** (CPR, DSR, DA1/DA2, DECRQM for every mode the
  shared parser knows, XTWINOPS size reports, XTVERSION, XTGETTCAP, DECRQSS,
  image probes, the in-band resize report of DECSET 2048) come from the Holder's
  own grid, cursor and modes, so they are correct for the PTY that asked and
  never cross the WAN. Modes the shared parser learns later (for example
  grapheme clustering, 2027) are reported with no Holder protocol change.
- **`OSC 7501` support queries** are answered by the Holder too, in stream
  order with the emulator's replies, through a queries-only mode of the shared
  OSC scanner that interprets no other product OSC (no alerts, clipboard, exit
  reports or status records: the Engine still owns those). A support probe now
  reads the status answer before DA1.
- **Appearance-dependent replies** (OSC 4/10/11/12 colors, `CSI ? 996 n`, the
  DECSET 2031 color-scheme report) come from a palette the Engine pushes in a
  new `TerminalPalette` frame (kind 52, JSON `TerminalPalette`): after every
  `ControlGranted`, and whenever the App's palette changes. The Holder keeps
  the last one in memory for its lifetime, so a detached program is still
  answered; before the first push colors stay unanswered, as before. A change of
  light/dark is reported at once to a program that enabled DECSET 2031. A
  palette push that meets a full Bridge is dropped; the next attach resends it.

Replies go into the Holder's existing bounded input queue right after the
output that asked, in one event loop with the PTY read and parse: a reply that
does not fit is dropped and the program's query times out, as before; PTY
reads never wait on it. The per-Holder cost is the stored palette (58 bytes)
and the existing OSC scanner's empty state, with no heap allocation until a
program sends an OSC; the queries-only scanner skips OSC payloads longer than
16 bytes without buffering them.

Negotiation is per controller attach, like `inline-images-v1`. The Engine
never requires the capability. The Holder names it in `HelloAck` only to a
controller at minor 19 or above; the Engine records it from each accepted
`HelloAck`, clears it on every reconnect, and sends `TerminalPalette` only
while it is recorded, because an older Holder closes the Bridge on the unknown
frame kind. A Holder refuses `TerminalPalette` from a controller that did not
negotiate it.

Compatibility, both directions:

- An older Holder (live Holders from earlier Helper builds keep running after
  an upgrade) is never sent the frame, does not name the capability, and keeps
  its minor 16 behavior: image probes only, with the Engine answering
  `OSC 7501` a round trip later. Its sessions are not refused or restarted;
  only Holders launched by the new Helper build answer queries.
- A new Holder with an older Engine attached answers every query except
  `OSC 7501`, which it leaves to that Engine so the program never receives
  two answers. With no controller attached, nobody else could answer, so the
  Holder answers `OSC 7501` too; an Engine that attaches later reads that
  output as replay and answers nothing.

The kitty keyboard query (`CSI ? u`) is answered only by a Holder that
negotiates kitty keyboard flags; see the next section.

## Kitty keyboard negotiation (protocol minor 20)

Protocol minor 20 adds `kitty-keyboard-v1`. Before it, a remote program's
`CSI ? u` probe went unanswered (the Holder kept the disabled keyboard
parser), so Claude Code, Neovim, fish and Codex fell back to legacy keys and
Shift+Enter or Ctrl-key disambiguation never turned on remotely, while the
same programs negotiated flags in a local session.

The input contract was already in place at minor 14 (`enhanced-keyboard-v1`):
the Holder publishes the five flag bits in `InputModes` with the matching
grid, the Engine commits them after validating that grid, the desktop App and
`session.send_key` encode keys with them, and controllers that cannot encode
them are refused while flags are active. Minor 20 only lets the Holder's
emulator negotiate:

- **Launch opt-in.** `LaunchRequest.keyboardEnhancements` (optional, omitted
  when false, so a launch without it is the exact prior JSON) asks the Helper
  to build the Holder's `HeadlessScreen` with
  `new_with_keyboard_enhancements`. The Engine sets it only for Helpers at
  minor 20 or newer; it is the input owner that encodes the flags. The parser
  choice is fixed for the Holder's life, so a program's first probe, which
  usually arrives before any attach, is answered from the start. Terminal
  reset and resize keep it.
- **Answers come from the Holder.** `CSI ? u`, `CSI > flags u`, `CSI < u` and
  `CSI = flags ; mode u` are handled by the one shared parser, so remote
  replies are byte-for-byte the local Engine's (`?<flags>u`, in stream order,
  ahead of DA1) and cross no network.
- **Named in `HelloAck`.** A negotiating Holder names `kitty-keyboard-v1` to a
  controller that negotiated `enhanced-keyboard-v1` at minor 20 or above. The
  Engine does not require it: the flags it encodes always come from
  `InputModes`, whichever Holder sent them.

Compatibility, both directions:

- Holders launched by older Helper builds keep the disabled parser: the probe
  times out and programs use legacy keys, as before. Nothing restarts them.
- An older Engine never sends the field and gets today's Holder. A new Holder
  that an older controller attaches to follows the minor 14 rules: an
  `enhanced-keyboard-v1` controller receives the flags; a controller without
  it is refused while flags are active, with the Holder and Agent preserved.

There is no extra memory, thread or wakeup: the kitty parser state is the
two bounded flag stacks the shared parser already carries.

## Session directory listing (protocol minor 21)

Protocol minor 21 adds the optional Helper capability `list-dir-v1` and the
one-shot `diri-remote list-dir` command, which Insert Path (⌘E) uses for
remote sessions. Minors 19 and 20 belong to `query-replies-v1` and
`kitty-keyboard-v1`; this minor lands after them.

- **Where it runs.** Like process facts, a short-lived Helper process started
  over the existing SSH ControlMaster answers it; the Holder, its PTY loop
  and the attach channel are not involved, and no frame kind is added. An idle
  session pays nothing: no thread, timer, socket or cache.
- **Identity.** The request carries the authenticated `SessionSelector` with a
  pinned incarnation. The Helper checks the token, incarnation and owner lock,
  then reads the session child's working directory (`/proc/<pid>/cwd`,
  `proc_pidinfo`) between two native birth observations, and rechecks the
  binding afterwards, so a recycled PID is never listed. Sessions without a
  captured child identity answer `process_facts_unsupported`.
- **Resolution.** `path` is read like a shell argument: empty is the child's
  live cwd, `~` and `~/…` the account `HOME`, absolute paths stand alone, and
  anything else is joined to the cwd. `.` is dropped; `..` is left for the
  kernel, as it would be for the program. Paths are NUL-free and at most
  4096 bytes.
- **Bounds.** One level, never recursive. At most 2,000 entries (`limit`,
  1..=2000), the lexicographically earliest kept in O(limit) memory; at most
  65,536 directory entries read; at most 1 MiB of JSON; a `timeoutMs`
  (1..=2000) deadline checked every 256 entries. Any bound sets `truncated`.
  An optional case-insensitive name `prefix` filters before the limit.
  Directories only unless `includeFiles`.
- **Symlinks.** Entry kinds come from the directory entry (no follow). A
  symlink costs one `stat` to report its target's kind (`directory`, `file`,
  `other` for missing targets) and is flagged `symlink`; it is never entered.
- **Errors.** Filesystem refusals are answers, not RPC failures: the result
  keeps `cwd` and the resolved `path` and sets `failure` to
  `permission_denied`, `not_found`, `not_a_directory` or `unreadable`.
  Diagnostics never include names, paths or the token.
- **Compatibility.** The Engine sends `list-dir` only through the session's
  own Helper build at minor 21 or above; older builds are refused before any
  SSH channel opens and `session.list_dir` answers `list_dir_unsupported`,
  which the app shows as the existing "Insert Path works in local sessions
  only". This is an optional operation, so the minor gate never touches
  close, restore or terminate. Unknown entry kinds and failure codes from a
  newer Helper decode as `other` / `unreadable`.
- **Engine and app.** `session.list_dir` follows `session.process_info`:
  the session handle is captured under the Registry, released before remote
  I/O, shares the four-request admission, and the same handle and host are
  rechecked before answering (`stale_session`). The deadline is 3 s. The
  picker lists the root level when it opens and fetches one more level when
  the query enters a known directory (Tab, or typing `dir/`), once per
  directory; fuzzy ranking runs over the levels fetched so far. Local
  sessions keep the app's whole-tree scan.

## Terminal clear (protocol minor 22)

Protocol minor 22 adds optional `terminal-clear-v1`, so Clear Screen and
Scrollback works in remote sessions as it does locally. Minors 19-21 belong to
`query-replies-v1`, `kitty-keyboard-v1` and `list-dir-v1`; this capability
must merge after them so a minor-22 Helper always defines all three.

A clear is an emulator mutation owned by the Holder, like a reset: it drops
history and every row above the cursor's logical line (a wrapped prompt keeps
its first row), leaves that line at the top and sends nothing to the child.
The PTY, process tree, incarnation, controller lease and raw output log are
untouched. On the alternate screen it is a no-op, because a full-screen
program owns that screen.

`TerminalClear` (frame kind 53, JSON) carries the controller epoch and the
expected incarnation and is admitted exactly like `TerminalReset`: a stale
epoch, a wrong incarnation or a controller that did not negotiate the
capability is refused with no state change. The capability requires
`terminal-reset-v1` in the same Hello, because a clear is announced through
the reset boundary: the Holder publishes parsed output first, applies the
clear, advances the reset generation and snapshot sequence and queues
`TerminalResetState` plus an authoritative `FullSnapshot`. The Engine
therefore drops in-flight scrollback reads and publishes a full grid to the
attached client, with no new Engine state. Acceptance means queued, not
applied; a clear is never coalesced, retained for reconnect or retried after
an uncertain write.

The Engine lists `terminal-clear-v1` in `Hello.requiredCapabilities` only for
a Helper at minor 22 or above and fails closed if the acknowledgement omits
it. A Holder rejects the request below minor 22 or without
`terminal-reset-v1`, and strips the capability from `HelloAck` for a
controller that did not ask. Older Holders never receive kind 53; the Engine
refuses locally and the control layer reports `terminal_clear_unsupported`,
which the desktop shows as an out-of-date Helper. The Engine answers
`cleared: false` without contacting the Holder when its mirror shows the
alternate screen. Footprint: one boolean per Holder connection.

## Grid history positions (protocol minor 23)

Protocol minor 23 adds optional `grid-history-v1`. Every primary-screen grid
(snapshot or delta) may carry a `GridHistory { origin, rows }`: `rows` is the
history length (the `liveStartRow` a `session.read_scrollback_cells` reply
made at that moment reports) and `origin` the rows that have left history
from its oldest end (row-limit recycling, the 4 MiB byte bound, `ED 3`). Both
are absolute, so a client compares any two grids it applied, across
coalesced, discarded or reseeded diffs: `(origin + rows) - (origin' + rows')`
lines scrolled into history between them and `origin - origin'` were evicted.
Either count going backwards (a new emulator after an Engine restart or Holder
replacement, a reflowing resize) means the two do not follow. The alternate
screen has no history and sends none. The vendored alacritty_terminal `Grid`
gains the `history_origin` counter (one `u64`, not serialized; see its
`DIRI-PATCH.md`).

Wire form: grid flag bit 6, then two LEB128 varints between the changed rows
and the annotation block, whose length must end the payload. That is 2 bytes
per grid for a fresh terminal, 3 at 10,000 rows of history, 5-6 once eviction
has run for a while. A decoder that predates it cannot skip the bytes when
annotations follow, so it is negotiated like `terminal-styles-v1` and only on
top of it: the Engine lists `grid-history-v1` in `Hello.requiredCapabilities`
for a Helper at minor 23 or above; a Holder rejects it below minor 23 or
without `terminal-styles-v1`, and strips positions from snapshots and deltas
for every controller that did not ask, naming the capability in `HelloAck`
only to one that did. Minors 19-22 belong to other optional capabilities;
this one is negotiated by name and assumes none of them. The Engine's mirror republishes the latest position with
a full update. Locally `AttachRequest.gridHistory` opts in; the Engine sends a
client without it the exact styled bytes from before, encoding a third form
only for a publication with a position while such a sink is attached.
Checkpoints, completed-run captures and previews keep the forms they had.

The client uses it to keep a live selection on its text. Before applying a
grid, a view that follows live takes the publisher's `rows` as its live
origin; old live rows `y + scrolled` are new rows `y`. Selected rows leaving
the live grid are copied into the view's row cache at their history numbers,
so the selection still paints when scrolled to and copies the same text with
no fetch. The selection is renumbered by eviction, dropped when any selected
cell shows different text at its new position (a rewrite, an erase, a footer
redraw), when its first row is evicted, and on any position that does not
follow. A reading view keeps the origin of its own fetches as before, but a
view that leaves live from a followed origin anchors to it, so output during
its first fetch no longer moves the rows being read. Without positions (an
older Engine or Holder, the alternate screen) the client keeps the earlier
rule: any repaint overlapping the selection drops it. No Holder task, timer,
queue or per-row state is added.

## Read-only output log ownership

Opening a raw output log as a reader never creates directories, creates a missing
log, or recovers/truncates an invalid header. Missing files, incomplete headers
(including a concurrent writer still creating one), bad magic and unsupported
versions return an error without changing bytes or inode. Only the existing log
writer owns creation/recovery. The Engine may retry a transient incomplete read;
it must not rewrite a live Holder's log to manufacture an empty baseline.
Before a new child is launched, the Engine may hold an explicitly pending,
in-memory reader view for a missing log. It creates no filesystem state and
refreshes only after the Holder creates the file; an existing invalid header
still fails. Adoption continues to require an existing valid log.

## Completed local terminal storage groundwork

The Engine retains the final terminal of a completed local held session so its
screen and history survive Engine replacement. The Registry binds each record to
its verified child birth and Holder epoch once (recovery-directory
`completed-run.json`); the held pump captures the emulator once after draining
the log to the exit marker; the events watcher publishes the artifact outside
the Registry lock into `completed-terminals/` beside the state file;
`session.read_screen` and `session.read_scrollback` serve it, revalidated, when
no live Session backs an exited local record; removal discards it. Pane
attachment, Find, remote records and GC beyond removal are not covered. Remote
records are rejected; the Remote Helper protocol, ownership and persistence
baseline are unchanged. See [completed terminal storage](docs/completed-terminal-storage.md).

A storage key captures the local SessionRecord identity/creation time and the
actual Holder's verified native child birth and epoch offset while it is alive.
Each key addresses an immutable version-1 artifact. An explicit expected key is
required for reads; directory scanning, timestamp selection and bare PID matching
are not supported. A future lifecycle integration must durably bind the current
record run, preserve prior completed artifacts across failed launch, and reject
stale reads after resume before enabling this path in the app.

Files contain observed exit metadata and the retained visible-grid/history cache
in a separate envelope, with SHA-256 integrity verification. They do not represent
the complete parser, inactive screen, full transcript, selection, query-delivery
receipts or exact input replay. The final raw offset is retained; raw-log replay
is not performed. Producers must establish complete PTY drain and genuine exit
before publication. Storage alone does not establish either fact.

Read admission is bounded before decoding: 4 KiB metadata, 16 MiB checkpoint,
10,000 history rows and 1,048,576 total decoded cells. The payload frames the existing grid, history-row, annotation and keyboard
codecs directly, without plist parsing. RLE row widths/counts are checked before
expansion; annotation JSON is separately bounded to 256 KiB per section. At most two storage operations are admitted concurrently.
These bounds do not claim a whole-process memory or latency benchmark. The caller
must perform storage work outside Registry and revalidate its pinned run afterward.

An already-existing owner-only directory is opened by descriptor; files use
no-follow, owner-only regular-file checks. Reads never create or repair files.
Writers create a private nonce file, sync its content, atomically publish without
replacing an existing run artifact, remove only their nonce and sync the directory.
A failed fsync returns an error even if publication became visible; visibility is
not evidence of a completed durability acknowledgement. No worker, timer, watcher,
Holder or manager is created by this primitive.

## Secret input awareness (local sessions)

A child reading a password silences echo while the kernel still assembles
lines. The PTY owner observes that with one `tcgetattr` on the master:
`ECHO` off with `ICANON` (or `ECHONL`) on. Raw-mode programs such as editors and
agent TUIs also run without echo but without canonical input, so they never
match, and the Engine additionally vetoes the sample while the emulator is on
the alternate screen. An unreadable termios, an exited child and a Holder that
predates the field all read as "not secret".

Nothing polls for this. The local Holder answers on request: `stat` additively
carries `secretInput`, sampled when the request is served, and a parked Holder
still takes no wakeups. The Engine asks at points it already visits: after a
processed output batch, around an input write, and on the quiet ticks that
already sample a shell's foreground group (every tick for one second after
output or input, then the two-second liveness cadence). Shell sessions reuse
that same stat, so they make no additional Holder connections.
Other sessions are asked only while the emulator shows neither the alternate
screen nor bracketed paste, so an agent composer costs no round trip.

The Engine publishes the result to attached clients as bit 6 of the Modes
frame's first byte. Older clients ignore the bit and older Engines never set it.
While it is set the Engine does not fold typed input into the first-prompt
title. The macOS app holds Secure Keyboard Entry only while the focused pane of
the active window shows a live session with the bit set, and releases it on
blur, window deactivation or close, deselection, a non-live attachment and quit.

Remote sessions always report `false`. `diri-remote` does not sample termios in
this revision and no Remote Helper protocol, capability or minor changed. A
later revision may add it only as a capability-negotiated additive message that
is never required for attach, close, kill or restore, so Holders from older
Helper builds keep working unchanged.

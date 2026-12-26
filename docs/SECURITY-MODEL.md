# Security model

Diri is a local developer tool that deliberately launches other powerful local
developer tools. It reduces orchestration mistakes; it is not a sandbox.

## Trust boundaries

### Desktop app and daemon

The app talks to a background daemon over local Unix sockets. The daemon owns
PTYs, terminal replay logs, worktrees, child processes, and persistent session
state. Socket and state paths are scoped to the current user. Another process
already running as that user should be treated as inside the same trust boundary.

The PTY holder lets sessions survive daemon restarts. Compatibility changes to
the holder protocol or on-disk registry must preserve existing sessions or ship
an explicit migration.

### Child tools

Shells, coding agents, hooks, MCP servers, and browser automation run with the
macOS user's privileges. They can read any files that user and macOS privacy
controls allow, use inherited environment variables, access configured
credentials, and make network requests. Diri does not inspect or approve each
operation they perform.

Use separate worktrees to avoid accidental edit collisions, not as a security
boundary. For untrusted code, use a dedicated OS account, VM, or container and
restrict credentials and network access there.

### Plugins

A plugin is code from someone else that the person adds, reviews and allows in Settings. The
JavaScript of its tab runs in one process per plugin (`diri-odin --plugin-host`) that the system
closes off before any of it is read: no files, no network, no other programs. The process can only
send Diri requests, and Diri checks each against the permissions that were allowed. Opening
something or writing to an agent also needs a recent click or key press in the tab.

It can ask to read files of the project, or of one other folder that its permission names
(`fs:read:~/notes`). Diri refuses links, files that hold keys, and folders such as `~/Library` where
every program keeps its data. A picture is only drawn or sent: the plugin learns its size.

What is allowed is a digest of the files, and it is checked again each time the plugin starts.
Plugins added from a folder are the exception, because their author is changing them: those are asked
about again only when they want more than before.

These are not closed off, and are marked as high risk where the person allows them:

- programs named in `exec:<program>`, which run with the person's privileges;
- MCP servers of a plugin that run on this computer;
- skills, which are instructions for agents that already have the person's privileges.

On Windows the process runs at low integrity, without child processes or generated code. It cannot
change the person's files, but code that broke out of the JavaScript engine could read them and use
the network.

An agent or any other program that runs as the person can edit Diri's own list of allowed plugins.
Approval guards against what an author ships, not against a program already inside this boundary.

### Remote nodes

Remote sessions cross the SSH boundary and run under the configured remote
account. Diri relies on SSH host verification, keys, and configuration; it does
not provide a separate encrypted relay or authorization layer. Prefer a
dedicated non-admin user and narrowly scoped credentials.

### Updates

The updater downloads a versioned ZIP from GitHub Releases, checks its SHA-256
from the release feed, verifies the code signature, requires the running app's
Team ID and bundle identifier, validates notarization, and refuses downgrades.
Published release assets are treated as immutable. Details are in
[UPDATING.md](https://github.com/cristicretu/diri/blob/v0.12.0/diri/UPDATING.md).

Linux packages do not update in place. Each Linux release file carries a
Sigstore signature made keylessly by the repository's `nightly.yml` workflow on
`main`; users verify it with `cosign verify-blob` as described in
[LINUX.md](https://github.com/cristicretu/diri/blob/v0.12.0/diri/LINUX.md#install).

## Sensitive data

Terminal replay logs can contain prompts, output, paths, and secrets emitted by
tools. PR monitoring, remote hosts, and third-party agents can send data to their
own services. Diri itself has no account, analytics, or telemetry service; see
[PRIVACY.md](../PRIVACY.md).

A password typed at a prompt that turns terminal echo off (`sudo`, `ssh`,
`read -s`) is never echoed, so it does not reach the replay log, scrollback, or
exports. While a local session is at such a prompt, Diri does not use typed
input to name the session, hides clipboard text in the paste review, and on
macOS holds Secure Keyboard Entry for the focused terminal so other apps cannot
observe the keystrokes. Remote sessions do not report this state yet, and a
program that reads secrets in raw mode and draws its own mask cannot be told
from any other full-screen program.

## Security assumptions

Diri assumes:

- macOS and the current user account are not already compromised;
- installed agents, MCP servers, hooks, and shell configuration are trusted;
- GitHub (including Actions OIDC), Sigstore, Apple code-signing/notarization,
  Homebrew, SSH, and dependency sources
  provide the guarantees documented by those systems;
- contributors and release operators protect their GitHub and Apple credentials.

## Reporting

Report boundary bypasses, unsafe IPC/update behavior, credential disclosure,
and unintended code execution privately through [SECURITY.md](../SECURITY.md).

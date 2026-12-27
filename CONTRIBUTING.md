# Contributing

Diri values reliable sessions, a compact interface, and clear behavior. A good
contribution solves a specific problem and keeps those properties intact.

## Choose a change

New here? Browse the [good first issues](https://github.com/cristicretu/diri/issues?q=is%3Aissue%20is%3Aopen%20label%3A%22good%20first%20issue%22).
Each one includes a starting point, a bounded scope, and verification steps.

- **Bugs:** include reproduction steps, expected behavior, and your environment
  in a [bug report](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml).
- **Fixes and docs:** open a focused PR. An issue is useful context, not a
  prerequisite for a small change.
- **Agent support:** launch commands and status rules live in
  [`diri-odin/src/terminal_manifests.odin`](diri-odin/src/terminal_manifests.odin).
- **Larger changes:** discuss the problem first, especially when adding a new
  trust boundary, persistent format, dependency, or compatibility commitment.
  Use [Discussions](https://github.com/cristicretu/diri/discussions) for early
  ideas and a [feature request](https://github.com/cristicretu/diri/issues/new?template=feature_request.yml)
  for a concrete proposal.

## Set up

Fork and clone the repository. Diri is written in [Odin](https://odin-lang.org) and
lives in [`diri-odin/`](diri-odin/). Read [its instructions](diri-odin/AGENTS.md)
before changing it.

- **macOS:** macOS 14 or newer with Xcode. Run `./build.sh` from `diri-odin/`.
- **Linux:** run `./build_linux.sh`; its first lines list the packages it needs.
- **Windows:** run `./build_windows.ps1` with the Visual Studio C++ tools.

Diri 1.0, the earlier Rust app, was removed after 0.12.0. Its source and docs
are at the [`v0.12.0`](https://github.com/cristicretu/diri/tree/v0.12.0) tag.

## Verify

Start with the narrowest relevant test. Before handing off, run the tests on the
platform you changed, from `diri-odin/`: `./build.sh --test` on macOS,
`./build_linux.sh --test` on Linux and `./build_windows.ps1 -Test` on Windows.
CI builds and tests all three platforms.

From the repository root, `./scripts/check.sh` runs the shell, release-feed and
dependency-license checks.

For documentation-only changes, check links and rendered output. Explain any
checks you could not run. Never include private prompts, credentials, or raw
session logs in fixtures or screenshots.

## Open a pull request

Keep one purpose per PR. Describe the problem, the resulting behavior, and
how you verified it. Link an issue when one exists. Include a screenshot or
short recording for interface changes.

If you change session lifecycle or persistence, explain what happens to running
sessions during restart, reconnect, and upgrade. If you change a protocol or
stored format, document compatibility. Update the relevant user guide when
behavior or setup changes.

CI must pass before merge. Reviews weigh correctness and session continuity
first, then performance and interface clarity. Keep new controls and
configuration justified by the problem they solve.

Contributions are licensed under [Apache-2.0](LICENSE) (under Section 5,
inbound contributions are licensed under the same terms); there is no CLA.
See [NOTICE](NOTICE) for attribution requirements and [TRADEMARK.md](TRADEMARK.md)
for brand usage.
[Governance](GOVERNANCE.md) covers project decisions, the
[Code of Conduct](CODE_OF_CONDUCT.md) covers participation, and
[Security](SECURITY.md) explains private vulnerability reporting.

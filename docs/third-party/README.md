# License texts

Diri's original source is licensed under the repository's [AGPL-3.0-only license](../../LICENSE). Distributed builds also include third-party dependencies governed by
their own terms.

- [GPL-3.0-or-later](GPL-3.0-or-later.txt) is included for the Zed packages Diri 1.0 used
  (source at the `v0.12.0` tag), conservatively treated as GPL-3.0-or-later because their
  crate manifests do not carry independent license metadata.
- `Apache-2.0.txt` covers Apache-2.0 dependencies and the herdr-adapted rules listed in `NOTICE`.
- `distortion-waves.txt` and `fluid-functionalism.txt` cover the MIT-licensed designs Diri Odin ports.
- `quickjs-ng.txt` covers QuickJS-NG, vendored in `diri-odin/src/vendor/quickjs/` for plugin tabs.
- `MPL-2.0.txt`, `gotd-td-MIT.txt`, and `modernc-sqlite-BSD-3-Clause.txt` cover the Go dependencies bundled in Diri Odin's local `diri-whatsapp` and `diri-telegram` helpers.

[`scripts/license-policy.json`](../../scripts/license-policy.json) records the
reviewed npm packages. The [license check](../../scripts/check-licenses.py) fails when
a shipped Worker gains a runtime npm dependency nobody reviewed.

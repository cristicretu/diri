//! The update feed diri fetches from the releases host.
//!
//! JSON rather than a Sparkle appcast: nothing in diri parses XML, and the
//! Swift app's appcast carries Sparkle-specific EdDSA signatures that this
//! updater does not use (see `crate::codesign` for the trust model).
//!
//! ```json
//! {
//!   "feed_version": 1,
//!   "releases": [
//!     {
//!       "version": "0.2.0",
//!       "url": "https://github.com/cristicretu/diri/releases/download/v0.2.0/diri-0.2.0-universal.zip",
//!       "size": 48210944,
//!       "sha256": "5f2e…",
//!       "minimum_system_version": "15.0",
//!       "published": "2026-07-26",
//!       "notes_url": "https://github.com/cristicretu/diri/releases/download/v0.2.0/diri-0.2.0.html"
//!     }
//!   ]
//! }
//! ```

use serde::{Deserialize, Serialize};

use crate::UpdateChannel;
use crate::bundle::Architecture;
use crate::net::MAX_ARCHIVE_BYTES;
use crate::version::Version;

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
pub struct Release {
    pub version: String,
    /// Zip of the notarized, stapled `diri.app` — not the DMG. See
    /// `crate::install` for why updates ship as an archive.
    pub url: String,
    /// Expected byte count, used for the download progress bar and as a cheap
    /// truncation check. Zero means "unknown".
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub sha256: Option<String>,
    #[serde(default)]
    pub minimum_system_version: Option<String>,
    /// CPUs this build runs on (`"arm64"`, `"x86_64"`). Missing means any:
    /// every build from before the field existed is universal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub architectures: Option<Vec<String>>,
    /// A build of the next major version, a different app, that everyone may
    /// be offered. Without it only [`UpdateChannel::Diri2Beta`] ever is.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub everyone: bool,
    #[serde(default)]
    pub published: Option<String>,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub notes_url: Option<String>,
    /// Source commit, which nightly rows carry so a build can be promoted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
}

impl Release {
    pub fn parsed_version(&self) -> Option<Version> {
        Version::parse(&self.version)
    }

    /// Whether this row is the app that replaces this one, not an update of it.
    pub fn is_successor(&self) -> bool {
        self.parsed_version()
            .is_some_and(|version| version.major >= crate::SUCCESSOR_MAJOR)
    }

    /// `None` when the release omits a floor, which reads as "runs anywhere".
    fn minimum_system(&self) -> Option<Version> {
        self.minimum_system_version
            .as_deref()
            .and_then(Version::parse)
    }

    pub fn runs_on(&self, architecture: Architecture) -> bool {
        self.architectures
            .as_ref()
            .is_none_or(|list| list.iter().any(|name| name == architecture.as_str()))
    }

    fn has_bounded_integrity_metadata(&self) -> bool {
        self.size > 0
            && self.size <= MAX_ARCHIVE_BYTES
            && self.sha256.as_deref().is_some_and(|digest| {
                digest.len() == 64 && digest.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
    }
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
pub struct Feed {
    #[serde(default)]
    pub feed_version: u32,
    #[serde(default)]
    pub releases: Vec<Release>,
}

/// What the installed build knows about itself when judging the feed.
#[derive(Clone, Copy, Debug)]
pub struct Eligibility<'a> {
    pub current: Version,
    /// macOS version of this machine, from `sw_vers -productVersion`.
    pub system: Version,
    /// Version string the user chose to skip, if any.
    pub skipped: Option<&'a str>,
}

impl Feed {
    pub fn parse(json: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(json)
    }

    /// Keeps the rows a channel may offer. The stable channel never offers a
    /// nightly, even one that strayed into its feed: `0.9.4-nightly.N` outranks
    /// stable `0.9.3`, so the row would walk stable users onto an untested build.
    ///
    /// No channel takes the next major from these feeds unless its row is
    /// marked for everyone, so one published too early, or by mistake, moves
    /// nobody. The Diri 2 beta channel gets its rows from a feed of its own.
    pub fn for_channel(mut self, channel: UpdateChannel) -> Self {
        self.releases
            .retain(|release| release.everyone || !release.is_successor());
        if channel != UpdateChannel::Nightly {
            self.releases.retain(|release| {
                !release
                    .parsed_version()
                    .is_some_and(|version| version.is_nightly())
            });
        }
        self
    }

    /// Drops the rows this Mac's CPU cannot run. Applied to every feed as it
    /// is read, so neither the offer nor the version picker ever sees one.
    pub fn for_architecture(mut self, architecture: Architecture) -> Self {
        self.releases
            .retain(|release| release.runs_on(architecture));
        self
    }

    /// The newest release when only Apple silicon can run it: what an Intel
    /// Mac is missing, for the one line that says so.
    pub fn newest_needing_apple_silicon(&self, against: Eligibility<'_>) -> Option<&Release> {
        self.newest_eligible(against).filter(|release| {
            release.runs_on(Architecture::Arm64) && !release.runs_on(Architecture::X86_64)
        })
    }

    /// The highest release worth offering, or `None` when the running build is
    /// already current.
    ///
    /// Entries that fail to parse are skipped rather than fatal: one bad hand-
    /// edited row in the feed must not strand every install on its old build.
    /// Only strictly-newer versions qualify, which is also what blocks a
    /// tampered feed from walking users back onto an older signed build.
    pub fn newest_eligible(&self, against: Eligibility<'_>) -> Option<&Release> {
        self.releases
            .iter()
            .filter(|release| {
                let Some(version) = release.parsed_version() else {
                    return false;
                };
                if !version.is_newer_than(against.current) {
                    return false;
                }
                if against.skipped.is_some_and(|skipped| {
                    Version::parse(skipped).is_some_and(|skipped| skipped == version)
                }) {
                    return false;
                }
                if release
                    .minimum_system()
                    .is_some_and(|minimum| minimum > against.system)
                {
                    return false;
                }
                !release.url.is_empty() && release.has_bounded_integrity_metadata()
            })
            .max_by_key(|release| release.parsed_version().unwrap_or_default())
    }

    /// Every release this machine could install, newest first, regardless of
    /// whether it is newer than the running build. This backs the explicit
    /// version picker; the automatic offer keeps going through
    /// [`Feed::newest_eligible`], whose newer-only rule still protects users
    /// who never asked to move.
    ///
    /// The same integrity requirements apply: a row without a bounded size and
    /// checksum, or one needing a newer macOS, is not an installable choice.
    pub fn installable(&self, system: Version) -> Vec<&Release> {
        let mut releases: Vec<(&Release, Version)> = self
            .releases
            .iter()
            .filter_map(|release| release.parsed_version().map(|version| (release, version)))
            .filter(|(release, _)| {
                !release.url.is_empty()
                    && release.has_bounded_integrity_metadata()
                    && release
                        .minimum_system()
                        .is_none_or(|minimum| minimum <= system)
            })
            .collect();
        releases.sort_by_key(|(_, version)| std::cmp::Reverse(*version));
        releases.dedup_by(|a, b| a.1 == b.1);
        releases.into_iter().map(|(release, _)| release).collect()
    }

    /// The installable release with exactly this version, if the feed has one.
    pub fn find(&self, version: Version, system: Version) -> Option<&Release> {
        self.installable(system)
            .into_iter()
            .find(|release| release.parsed_version() == Some(version))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CURRENT: Version = Version::new(0, 4, 2);
    const SYSTEM: Version = Version::new(15, 5, 0);

    fn eligibility() -> Eligibility<'static> {
        Eligibility {
            current: CURRENT,
            system: SYSTEM,
            skipped: None,
        }
    }

    fn release(version: &str) -> Release {
        Release {
            version: version.to_owned(),
            url: format!("https://example.test/diri-{version}.zip"),
            size: 1,
            sha256: Some("0".repeat(64)),
            ..Release::default()
        }
    }

    #[test]
    fn parses_a_minimal_feed() {
        let feed = Feed::parse(
            r#"{"feed_version":1,"releases":[{"version":"0.5.0","url":"https://example.test/a.zip"}]}"#,
        )
        .expect("feed parses");
        assert_eq!(feed.feed_version, 1);
        assert_eq!(feed.releases[0].version, "0.5.0");
        assert_eq!(feed.releases[0].size, 0);
        assert!(feed.releases[0].sha256.is_none());
    }

    /// Byte-for-byte shape of what `diri/scripts/release.sh` writes. If the
    /// script's JSON and this parser ever drift, every install silently stops
    /// updating — so the document itself is the fixture.
    #[test]
    fn parses_the_feed_the_release_script_generates() {
        let feed = Feed::parse(
            r#"{
  "feed_version": 1,
  "releases": [
    {
      "version": "0.2.0",
      "url": "https://github.com/cristicretu/diri/releases/download/v0.2.0/diri-0.2.0-universal.zip",
      "size": 48210944,
      "sha256": "3f786850e387550fdab836ed7e6dc881de23001b4f6d1f4e1a1e0c2a7b3c4d5e",
      "minimum_system_version": "15.0",
      "published": "2026-07-26",
      "notes_url": "https://github.com/cristicretu/diri/releases/download/v0.2.0/diri-0.2.0.html"
    },
    {
      "version": "0.1.0",
      "url": "https://github.com/cristicretu/diri/releases/download/v0.2.0/diri-0.1.0-universal.zip",
      "size": 48102400,
      "sha256": "2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae",
      "minimum_system_version": "15.0",
      "published": "2026-07-20"
    }
  ]
}
"#,
        )
        .expect("the release script's feed parses");

        let offered = feed
            .newest_eligible(Eligibility {
                current: Version::new(0, 1, 0),
                system: SYSTEM,
                skipped: None,
            })
            .expect("0.2.0 is newer than 0.1.0");
        assert_eq!(offered.version, "0.2.0");
        assert_eq!(offered.size, 48_210_944);
        assert!(offered.sha256.is_some());
        assert!(offered.notes_url.is_some());
        assert!(offered.url.ends_with("diri-0.2.0-universal.zip"));

        // The same feed offers nothing once 0.2.0 is installed.
        assert!(
            feed.newest_eligible(Eligibility {
                current: Version::new(0, 2, 0),
                system: SYSTEM,
                skipped: None,
            })
            .is_none()
        );
    }

    #[test]
    fn picks_the_highest_newer_release() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![release("0.4.3"), release("0.6.0"), release("0.5.1")],
        };
        assert_eq!(
            feed.newest_eligible(eligibility())
                .map(|r| r.version.as_str()),
            Some("0.6.0")
        );
    }

    #[test]
    fn never_offers_the_current_or_an_older_build() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![release("0.4.2"), release("0.4.1"), release("0.1.0")],
        };
        assert!(feed.newest_eligible(eligibility()).is_none());
    }

    #[test]
    fn honors_the_skipped_version_but_still_offers_later_ones() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![release("0.5.0"), release("0.6.0")],
        };
        let skipping = Eligibility {
            skipped: Some("0.6.0"),
            ..eligibility()
        };
        assert_eq!(
            feed.newest_eligible(skipping).map(|r| r.version.as_str()),
            Some("0.5.0")
        );
    }

    #[test]
    fn skips_releases_that_need_a_newer_macos() {
        let mut too_new = release("0.7.0");
        too_new.minimum_system_version = Some("26.0".to_owned());
        let feed = Feed {
            feed_version: 1,
            releases: vec![too_new, release("0.5.0")],
        };
        assert_eq!(
            feed.newest_eligible(eligibility())
                .map(|r| r.version.as_str()),
            Some("0.5.0")
        );
    }

    #[test]
    fn a_malformed_row_does_not_hide_the_good_ones() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![
                release("nightly"),
                Release {
                    version: "0.9.0".to_owned(),
                    url: String::new(),
                    ..Release::default()
                },
                release("0.5.0"),
            ],
        };
        assert_eq!(
            feed.newest_eligible(eligibility())
                .map(|r| r.version.as_str()),
            Some("0.5.0")
        );
    }

    #[test]
    fn skips_releases_without_bounded_size_and_checksum_metadata() {
        let mut missing_size = release("0.7.0");
        missing_size.size = 0;
        let mut huge = release("0.8.0");
        huge.size = MAX_ARCHIVE_BYTES + 1;
        let mut bad_digest = release("0.9.0");
        bad_digest.sha256 = Some("not-a-digest".into());
        let feed = Feed {
            feed_version: 1,
            releases: vec![missing_size, huge, bad_digest],
        };
        assert!(feed.newest_eligible(eligibility()).is_none());
    }

    #[test]
    fn installable_lists_older_and_current_builds_newest_first() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![
                release("0.4.0"),
                release("0.4.2"),
                release("0.5.0"),
                release("0.4.1"),
            ],
        };
        let versions: Vec<&str> = feed
            .installable(SYSTEM)
            .iter()
            .map(|release| release.version.as_str())
            .collect();
        assert_eq!(versions, ["0.5.0", "0.4.2", "0.4.1", "0.4.0"]);
        // The automatic offer is unchanged by the picker's broader view.
        assert_eq!(
            feed.newest_eligible(eligibility())
                .map(|r| r.version.as_str()),
            Some("0.5.0")
        );
    }

    #[test]
    fn installable_keeps_the_integrity_and_macos_rules() {
        let mut unbounded = release("0.4.0");
        unbounded.sha256 = None;
        let mut too_new = release("0.4.1");
        too_new.minimum_system_version = Some("99.0".into());
        let mut unparseable = release("nightly");
        unparseable.version = "nightly".into();
        let feed = Feed {
            feed_version: 1,
            releases: vec![unbounded, too_new, unparseable, release("0.3.9")],
        };
        let versions: Vec<&str> = feed
            .installable(SYSTEM)
            .iter()
            .map(|release| release.version.as_str())
            .collect();
        assert_eq!(versions, ["0.3.9"]);
    }

    #[test]
    fn find_matches_an_exact_version_only() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![release("0.4.0"), release("0.4.2")],
        };
        assert_eq!(
            feed.find(Version::new(0, 4, 0), SYSTEM)
                .map(|r| r.version.as_str()),
            Some("0.4.0")
        );
        assert!(feed.find(Version::new(0, 4, 1), SYSTEM).is_none());
    }

    #[test]
    fn the_stable_channel_never_offers_a_nightly() {
        let feed = Feed {
            feed_version: 1,
            releases: vec![release("0.4.3-nightly.202610070417"), release("0.4.1")],
        };
        let stable = feed.clone().for_channel(UpdateChannel::Stable);
        assert_eq!(stable.newest_eligible(eligibility()), None);
        assert!(
            stable
                .installable(SYSTEM)
                .iter()
                .all(|r| r.version == "0.4.1")
        );

        let nightly = feed.for_channel(UpdateChannel::Nightly);
        assert_eq!(
            nightly
                .newest_eligible(eligibility())
                .map(|r| r.version.as_str()),
            Some("0.4.3-nightly.202610070417")
        );
    }

    #[test]
    fn a_nightly_build_is_offered_the_next_nightly_then_the_promoted_release() {
        let on_nightly = Eligibility {
            current: Version::parse("0.4.3-nightly.202610060417").unwrap(),
            ..eligibility()
        };
        let feed = Feed {
            feed_version: 1,
            releases: vec![
                release("0.4.3-nightly.202610050417"),
                release("0.4.3-nightly.202610070417"),
            ],
        };
        assert_eq!(
            feed.newest_eligible(on_nightly).map(|r| r.version.as_str()),
            Some("0.4.3-nightly.202610070417")
        );
        // Switched to stable, the promoted 0.4.3 is newer than any 0.4.3 nightly.
        let stable = Feed {
            feed_version: 1,
            releases: vec![release("0.4.3"), release("0.4.2")],
        }
        .for_channel(UpdateChannel::Stable);
        assert_eq!(
            stable
                .newest_eligible(on_nightly)
                .map(|r| r.version.as_str()),
            Some("0.4.3")
        );
    }

    #[test]
    fn nightly_rows_keep_their_source_commit() {
        let feed = Feed::parse(
            r#"{"feed_version":1,"releases":[{"version":"0.9.4-nightly.202610070417","url":"https://example.test/a.zip","commit":"0123456789abcdef0123456789abcdef01234567"}]}"#,
        )
        .expect("feed with a commit parses");
        assert_eq!(
            feed.releases[0].commit.as_deref(),
            Some("0123456789abcdef0123456789abcdef01234567")
        );
    }

    fn built_for(version: &str, architectures: Option<&[&str]>) -> Release {
        Release {
            architectures: architectures
                .map(|names| names.iter().map(|name| (*name).to_owned()).collect()),
            ..release(version)
        }
    }

    #[test]
    fn a_release_is_offered_only_to_the_cpus_it_lists() {
        use Architecture::{Arm64, X86_64};
        for (listed, arm64, x86_64) in [
            (None, true, true),
            (Some(&["arm64", "x86_64"][..]), true, true),
            (Some(&["arm64"][..]), true, false),
            (Some(&["x86_64"][..]), false, true),
            (Some(&["riscv64"][..]), false, false),
            (Some(&[][..]), false, false),
        ] {
            let feed = Feed {
                feed_version: 1,
                releases: vec![built_for("2.0.0", listed), release("0.4.3")],
            };
            for (cpu, offered) in [(Arm64, arm64), (X86_64, x86_64)] {
                let feed = feed.clone().for_architecture(cpu);
                let expected = if offered { "2.0.0" } else { "0.4.3" };
                assert_eq!(
                    feed.newest_eligible(eligibility()).unwrap().version,
                    expected,
                    "{listed:?} on {cpu:?}"
                );
                assert_eq!(
                    feed.find(Version::new(2, 0, 0), SYSTEM).is_some(),
                    offered,
                    "the version picker follows the same rule: {listed:?} on {cpu:?}"
                );
            }
        }
    }

    #[test]
    fn architectures_parse_from_the_feed_and_may_be_missing_or_null() {
        let feed = Feed::parse(
            r#"{"feed_version":1,"releases":[
                {"version":"2.0.0","url":"https://example.test/a.zip","architectures":["arm64"]},
                {"version":"0.12.0","url":"https://example.test/b.zip"},
                {"version":"0.11.6","url":"https://example.test/c.zip","architectures":null}]}"#,
        )
        .expect("feed parses");
        let intel: Vec<bool> = feed
            .releases
            .iter()
            .map(|release| release.runs_on(Architecture::X86_64))
            .collect();
        assert_eq!(intel, [false, true, true]);
    }

    #[test]
    fn only_a_newest_release_without_an_intel_build_needs_apple_silicon() {
        let newest = |releases| {
            Feed {
                feed_version: 1,
                releases,
            }
            .newest_needing_apple_silicon(eligibility())
            .map(|release| release.version.clone())
        };
        let arm64 = Some(&["arm64"][..]);
        assert_eq!(
            newest(vec![built_for("2.0.0", arm64), release("0.4.3")]).as_deref(),
            Some("2.0.0")
        );
        assert_eq!(newest(vec![release("0.4.3")]), None);
        // Already newer than everything the feed has for Apple silicon.
        assert_eq!(newest(vec![built_for("0.4.1", arm64)]), None);
    }
}

//! Drives Diri 1.0's own updater crate against a local feed, for scripts/rehearse_cutover.sh and
//! scripts/go_back_e2e.py. They copy this file into a scratch crate that depends on the real
//! `diri-updater`.
//!
//!   rehearse check <app> <host> <cache> <channel> <arm64|x86_64>   the offered version, or "none"
//!   rehearse stage <app> <host> <cache> <channel>     download + every check 1.0 makes
//!   rehearse install <app> <host> <cache> <channel>   the same without Gatekeeper, then the swap
//!
//! <channel> is what 1.0's setting saves: stable, nightly or diri2_beta.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use diri_updater::bundle::Architecture;
use diri_updater::version::Version;
use diri_updater::{UpdateChannel, Updater, UpdaterConfig, codesign, install};

fn plist(app: &Path, key: &str) -> String {
    let output = std::process::Command::new("/usr/bin/defaults")
        .arg("read")
        .arg(app.join("Contents/Info.plist"))
        .arg(key)
        .output()
        .expect("defaults runs");
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

fn updater(app: &Path, host: &str, cache: &Path, channel: &str, architecture: Architecture) -> Updater {
    let feed = |name: &str| format!("https://{host}/{name}");
    let updater = Updater::new(UpdaterConfig {
        feed_url: feed("appcast.json"),
        feed_v2_url: Some(feed("appcast-v2.json")),
        architecture,
        nightly_feed_url: feed("nightly.json"),
        diri2_beta_feed_url: Some(feed("appcast-diri2-beta.json")),
        releases_host: host.to_owned(),
        mirror: None,
        current_version: Version::parse(&plist(app, "CFBundleShortVersionString"))
            .expect("the installed app has a version"),
        bundle: app.to_owned(),
        cache_dir: cache.to_owned(),
        installed_signature: codesign::signature_of(app).expect("the installed app is signed"),
    });
    updater.set_channel(match channel {
        "stable" => UpdateChannel::Stable,
        "nightly" => UpdateChannel::Nightly,
        "diri2_beta" => UpdateChannel::Diri2Beta,
        other => panic!("no channel {other}"),
    });
    updater
}

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().collect();
    let app = PathBuf::from(&arguments[2]);
    let (host, cache) = (&arguments[3], PathBuf::from(&arguments[4]));
    let architecture = match arguments.get(6).map(String::as_str) {
        Some("x86_64") => Architecture::X86_64,
        _ => Architecture::Arm64,
    };
    let updater = updater(&app, host, &cache, &arguments[5], architecture);
    let offered = updater.check(None).expect("the feed is readable");
    if arguments[1] == "check" {
        println!("{}", offered.map_or("none".to_owned(), |release| release.version));
        return ExitCode::SUCCESS;
    }
    let release = offered.expect("a release is offered");
    let archive = updater.download(&release, |_| {}).expect("download and checksum");
    if arguments[1] == "stage" {
        return match updater.stage(&release, &archive) {
            Ok(staged) => {
                println!("accepted {}", staged.app.display());
                ExitCode::SUCCESS
            }
            Err(error) => {
                println!("refused: {error}");
                ExitCode::from(3)
            }
        };
    }
    // Updater::stage with its Gatekeeper call left out, which only a notarized build passes.
    let directory = cache.join(&release.version);
    let staged = install::unpack(archive.path(), &directory.join("staged")).expect("unpack");
    let installed = codesign::signature_of(&app).expect("signature");
    let found = codesign::signature_of(&staged).expect("signature");
    codesign::check_identity(
        &found,
        installed.team_identifier.as_deref().expect("team"),
        installed.identifier.as_deref(),
    )
    .expect("same team and bundle id");
    assert_eq!(plist(&staged, "CFBundleShortVersionString"), release.version);
    // `false`: the helper swaps the bundles and opens nothing. It waits for this process to exit.
    install::launch_installer(&staged, &app, &directory, false).expect("the swap helper starts");
    println!("{}", directory.join("install.log").display());
    ExitCode::SUCCESS
}

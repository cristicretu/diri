//! The mirror fallback end to end, through real curl: GitHub stand-ins that
//! fail in each way blocked networks fail, and a fake mirror served over real
//! HTTPS by `openssl s_server` with a throwaway certificate only these tests
//! trust.

use std::io::Write as _;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use super::*;

const TAG: &str = "v1.9.9";
const FILE: &str = "diri-1.9.9-universal.zip";
const ARCHIVE: &[u8] = b"pretend this is a notarized diri.app, zipped";

/// An HTTPS server for the files under its root.
struct TlsServer {
    host: String,
    cacert: PathBuf,
    child: Child,
    _keys: tempfile::TempDir,
}

impl TlsServer {
    fn start(root: &Path) -> Self {
        Self::start_as(root, "-WWW")
    }

    /// `-WWW` serves files as they are; `-HTTP` serves files that each hold a
    /// whole HTTP response, which is how a test answers 404.
    fn start_as(root: &Path, mode: &str) -> Self {
        let keys = tempfile::tempdir().expect("key dir");
        let cert = keys.path().join("cert.pem");
        let key = keys.path().join("key.pem");
        let status = Command::new("/usr/bin/openssl")
            .args([
                "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            ])
            .args(["-subj", "/CN=127.0.0.1"])
            .args(["-addext", "subjectAltName=IP:127.0.0.1"])
            .args(["-addext", "basicConstraints=critical,CA:FALSE"])
            .args(["-addext", "extendedKeyUsage=serverAuth"])
            .arg("-keyout")
            .arg(&key)
            .arg("-out")
            .arg(&cert)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .expect("openssl runs");
        assert!(status.success(), "test certificate");

        let port = free_port();
        let child = Command::new("/usr/bin/openssl")
            .args(["s_server", mode, "-quiet", "-accept", &port.to_string()])
            .arg("-cert")
            .arg(&cert)
            .arg("-key")
            .arg(&key)
            .current_dir(root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("openssl s_server starts");
        let deadline = Instant::now() + Duration::from_secs(10);
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(Instant::now() < deadline, "s_server never listened");
            std::thread::sleep(Duration::from_millis(20));
        }
        Self {
            host: format!("127.0.0.1:{port}"),
            cacert: cert,
            child,
            _keys: keys,
        }
    }
}

impl Drop for TlsServer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .and_then(|listener| listener.local_addr())
        .expect("a free port")
        .port()
}

/// Accepts connections and never says a word: a route that black-holes TLS.
fn silent_host() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let host = format!("127.0.0.1:{}", listener.local_addr().expect("addr").port());
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            held.push(stream);
        }
    });
    host
}

/// Answers the TLS handshake with plain text: an intercepting middlebox.
fn plaintext_host() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let host = format!("127.0.0.1:{}", listener.local_addr().expect("addr").port());
    std::thread::spawn(move || {
        for mut stream in listener.incoming().flatten() {
            let _ = stream.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        }
    });
    host
}

/// Nothing listens on the discard port.
const REFUSING_HOST: &str = "127.0.0.1:9";

fn sha256(bytes: &[u8]) -> String {
    let directory = tempfile::tempdir().expect("temp dir");
    let path = directory.path().join("bytes");
    std::fs::write(&path, bytes).expect("write");
    let output = Command::new("/usr/bin/shasum")
        .args(["-a", "256"])
        .arg(&path)
        .output()
        .expect("shasum");
    String::from_utf8_lossy(&output.stdout)
        .split_whitespace()
        .next()
        .expect("digest")
        .to_owned()
}

fn feed_json(release_url: &str) -> String {
    serde_json::json!({
        "feed_version": 1,
        "releases": [{
            "version": "1.9.9",
            "url": release_url,
            "size": ARCHIVE.len(),
            "sha256": sha256(ARCHIVE),
        }]
    })
    .to_string()
}

fn github_url(github: &str) -> String {
    format!("https://{github}/cristicretu/diri/releases/download/{TAG}/{FILE}")
}

/// A release host's file tree: the feed, and the archive at the mirror's path.
fn site(feed: &str, archive: &[u8]) -> tempfile::TempDir {
    let root = tempfile::tempdir().expect("site root");
    std::fs::write(root.path().join("appcast.json"), feed).expect("feed");
    let release = root.path().join("releases/download").join(TAG);
    std::fs::create_dir_all(&release).expect("release dir");
    std::fs::write(release.join(FILE), archive).expect("archive");
    root
}

struct Fixture {
    updater: Updater,
    _mirror: TlsServer,
    _site: tempfile::TempDir,
    _home: tempfile::TempDir,
}

/// An updater whose "GitHub" is `github` and whose mirror serves `feed` and
/// `archive`.
fn fixture(github: &str, feed: &str, archive: &[u8]) -> Fixture {
    let site = site(feed, archive);
    let mirror = TlsServer::start(site.path());
    let home = tempfile::tempdir().expect("home");
    let config = UpdaterConfig {
        feed_url: format!(
            "https://{github}/cristicretu/diri/releases/latest/download/appcast.json"
        ),
        feed_v2_url: None,
        architecture: bundle::Architecture::Arm64,
        nightly_feed_url: format!(
            "https://{github}/cristicretu/diri/releases/download/nightly/appcast.json"
        ),
        diri2_beta_feed_url: None,
        releases_host: github.to_owned(),
        mirror: Some(Mirror::new(&mirror.host).expect("mirror host")),
        current_version: Version::new(0, 1, 0),
        bundle: home.path().join("diri.app"),
        cache_dir: home.path().join("updates"),
        installed_signature: SignatureInfo::default(),
    };
    let updater = Updater::with_http(
        config,
        test_http(&mirror.cacert),
        Duration::from_millis(500),
    );
    Fixture {
        updater,
        _mirror: mirror,
        _site: site,
        _home: home,
    }
}

fn test_http(cacert: &Path) -> Http {
    Http {
        connect_timeout_seconds: 3,
        feed_timeout_seconds: 5,
        download_timeout_seconds: 10,
        cacert: Some(cacert.to_path_buf()),
        ..Http::new()
    }
}

fn check_from_mirror(github: &str, expected_github_error: &'static str) -> Fixture {
    let fixture = fixture(github, &feed_json(&github_url(github)), ARCHIVE);
    let release = fixture
        .updater
        .check(None)
        .expect("the mirror answers the check")
        .expect("1.9.9 is offered");
    assert_eq!(release.version, "1.9.9");
    assert_eq!(
        fixture.updater.take_source(),
        Some(SourceReport {
            source: Source::Mirror,
            github_error: Some(expected_github_error),
            mirror_error: None,
        })
    );
    fixture
}

#[test]
fn a_refused_github_is_replaced_by_the_mirror_for_feed_and_archive() {
    let fixture = check_from_mirror(REFUSING_HOST, "connect");
    let release = fixture
        .updater
        .check(None)
        .expect("check")
        .expect("release");
    fixture.updater.take_source();

    let archive = fixture
        .updater
        .download(&release, |_| {})
        .expect("the mirror's archive matches the feed");
    assert_eq!(std::fs::read(&archive).expect("archive"), ARCHIVE);
    assert_eq!(
        fixture.updater.take_source(),
        Some(SourceReport {
            source: Source::Mirror,
            github_error: Some("skipped"),
            mirror_error: None,
        }),
        "the feed came from the mirror, so the archive goes there first"
    );
}

#[test]
fn an_unresolvable_github_is_replaced_by_the_mirror() {
    check_from_mirror("diri-updates-test.invalid", "dns");
}

#[test]
fn a_tls_intercepted_github_is_replaced_by_the_mirror() {
    check_from_mirror(&plaintext_host(), "tls");
}

#[test]
fn a_black_holed_github_costs_only_the_hedge_delay() {
    let started = Instant::now();
    check_from_mirror(&silent_host(), "slow");
    assert!(
        started.elapsed() < Duration::from_secs(4),
        "fell back after {:?}, not after GitHub's timeout",
        started.elapsed()
    );
}

#[test]
fn a_download_github_drops_falls_back_to_the_mirror() {
    // The feed came from GitHub (simulated by never fetching it), so GitHub
    // is tried first and the mirror only after its route fails.
    let fixture = fixture(REFUSING_HOST, "{}", ARCHIVE);
    let release = Feed::parse(&feed_json(&github_url(REFUSING_HOST)))
        .expect("feed")
        .releases[0]
        .clone();
    let archive = fixture.updater.download(&release, |_| {}).expect("mirror");
    assert_eq!(std::fs::read(&archive).expect("archive"), ARCHIVE);
    assert_eq!(
        fixture.updater.take_source(),
        Some(SourceReport {
            source: Source::Mirror,
            github_error: Some("connect"),
            mirror_error: None,
        })
    );
}

#[test]
fn a_tampered_mirror_archive_is_rejected_and_deleted() {
    let mut tampered = ARCHIVE.to_vec();
    tampered[0] ^= 0xff;
    let fixture = fixture(
        REFUSING_HOST,
        &feed_json(&github_url(REFUSING_HOST)),
        &tampered,
    );
    let release = fixture
        .updater
        .check(None)
        .expect("check")
        .expect("release");

    let error = fixture
        .updater
        .download(&release, |_| {})
        .expect_err("bytes that do not match the feed are never staged");
    assert!(matches!(error, UpdateError::Integrity(_)), "{error}");
    assert!(
        !fixture
            .updater
            .release_dir(&release)
            .join("diri.zip")
            .exists(),
        "the rejected archive is removed"
    );
    let report = fixture.updater.take_source().expect("report");
    assert_eq!(report.source, Source::Mirror);
}

#[test]
fn an_oversized_mirror_archive_is_rejected() {
    let mut padded = ARCHIVE.to_vec();
    padded.extend_from_slice(&[0; 4096]);
    let fixture = fixture(
        REFUSING_HOST,
        &feed_json(&github_url(REFUSING_HOST)),
        &padded,
    );
    let release = fixture
        .updater
        .check(None)
        .expect("check")
        .expect("release");
    let error = fixture
        .updater
        .download(&release, |_| {})
        .expect_err("more bytes than the feed declared");
    assert!(matches!(error, UpdateError::Integrity(_)), "{error}");
}

#[test]
fn a_mirror_feed_cannot_point_downloads_at_another_host() {
    // A mirror rewriting the archive URL — to itself or anywhere else — is
    // refused: archive URLs must name GitHub; the client derives the mirror
    // path on its own.
    let site = site("{}", ARCHIVE);
    let mirror = TlsServer::start(site.path());
    let hijacked = format!("https://{}/releases/download/{TAG}/{FILE}", mirror.host);
    std::fs::write(site.path().join("appcast.json"), feed_json(&hijacked)).expect("feed");
    let home = tempfile::tempdir().expect("home");
    let updater = Updater::with_http(
        UpdaterConfig {
            feed_url: format!("https://{REFUSING_HOST}/appcast.json"),
            feed_v2_url: None,
            architecture: bundle::Architecture::Arm64,
            nightly_feed_url: format!("https://{REFUSING_HOST}/nightly/appcast.json"),
            diri2_beta_feed_url: None,
            releases_host: REFUSING_HOST.to_owned(),
            mirror: Some(Mirror::new(&mirror.host).expect("host")),
            current_version: Version::new(0, 1, 0),
            bundle: home.path().join("diri.app"),
            cache_dir: home.path().join("updates"),
            installed_signature: SignatureInfo::default(),
        },
        test_http(&mirror.cacert),
        Duration::from_millis(500),
    );
    let release = updater.check(None).expect("check").expect("release");
    let error = updater
        .download(&release, |_| {})
        .expect_err("the mirror named its own URL");
    assert!(matches!(error, UpdateError::UntrustedUrl(_)), "{error}");
}

#[test]
fn a_healthy_github_serves_the_archive_and_the_mirror_is_never_read() {
    // GitHub serves the genuine archive; the mirror would serve tampered
    // bytes, so success proves the mirror was not consulted.
    let github_site = tempfile::tempdir().expect("github root");
    let release_dir = github_site
        .path()
        .join("cristicretu/diri/releases/download")
        .join(TAG);
    std::fs::create_dir_all(&release_dir).expect("dir");
    std::fs::write(release_dir.join(FILE), ARCHIVE).expect("archive");
    let github = TlsServer::start(github_site.path());

    let mut tampered = ARCHIVE.to_vec();
    tampered[0] ^= 0xff;
    let fixture = fixture(&github.host, "{}", &tampered);
    let release = Feed::parse(&feed_json(&github_url(&github.host)))
        .expect("feed")
        .releases[0]
        .clone();
    let updater = Updater::with_http(
        fixture.updater.config.clone(),
        Http {
            // Trust both throwaway certificates.
            cacert: Some(bundle_of(
                &[&github.cacert, &fixture._mirror.cacert],
                &fixture._home,
            )),
            ..fixture.updater.http.clone()
        },
        Duration::from_millis(500),
    );
    let archive = updater
        .download(&release, |_| {})
        .expect("GitHub serves it");
    assert_eq!(std::fs::read(&archive).expect("archive"), ARCHIVE);
    assert_eq!(updater.take_source(), Some(SourceReport::github()));
}

fn bundle_of(certs: &[&Path], directory: &tempfile::TempDir) -> PathBuf {
    let path = directory.path().join("ca-bundle.pem");
    let mut bundle = Vec::new();
    for cert in certs {
        bundle.extend(std::fs::read(cert).expect("cert"));
    }
    std::fs::write(&path, bundle).expect("bundle");
    path
}

// ---------------------------------------------------------------------------
// The architecture-aware feed, against a GitHub that answers in whole HTTP
// responses, 404s included.

const REPO: &str = "cristicretu/diri/releases";
const V1: &str = "latest/download/appcast.json";
const V2: &str = "download/updates/appcast-v2.json";
const NIGHTLY: &str = "download/nightly/appcast.json";
const BETA: &str = "download/updates/appcast-diri2-beta.json";

struct GitHub {
    root: tempfile::TempDir,
    server: TlsServer,
}

impl GitHub {
    fn new() -> Self {
        let root = tempfile::tempdir().expect("root");
        let server = TlsServer::start_as(root.path(), "-HTTP");
        let github = Self { root, server };
        for feed in [V1, V2, NIGHTLY, BETA] {
            github.serve(feed, 404, b"");
        }
        github
    }

    fn serve(&self, path: &str, status: u16, body: &[u8]) {
        let file = self.root.path().join(REPO).join(path);
        std::fs::create_dir_all(file.parent().expect("parent")).expect("dirs");
        let mut response = format!(
            "HTTP/1.0 {status} X\r\nContent-Length: {}\r\n\r\n",
            body.len()
        )
        .into_bytes();
        response.extend_from_slice(body);
        std::fs::write(file, response).expect("response");
    }

    fn url(&self, path: &str) -> String {
        format!("https://{}/{REPO}/{path}", self.server.host)
    }

    /// Serves a feed of `(version, architectures)` rows.
    fn feed(&self, path: &str, rows: &[(&str, Option<&[&str]>)]) {
        let rows: Vec<_> = rows
            .iter()
            .map(|(version, architectures)| {
                let mut row = serde_json::json!({
                    "version": version,
                    "url": self.url(&format!("download/v{version}/diri-{version}.zip")),
                    "size": 1,
                    "sha256": "0".repeat(64),
                });
                // A leading "+" marks the row as out for everyone.
                if let Some(version) = version.strip_prefix('+') {
                    row["version"] = serde_json::json!(version);
                    row["everyone"] = serde_json::json!(true);
                }
                if let Some(architectures) = architectures {
                    row["architectures"] = serde_json::json!(architectures);
                }
                row
            })
            .collect();
        let feed = serde_json::json!({ "feed_version": 1, "releases": rows });
        self.serve(path, 200, feed.to_string().as_bytes());
    }

    fn updater(&self, architecture: bundle::Architecture, current: &str, home: &Path) -> Updater {
        let config = UpdaterConfig {
            feed_url: self.url(V1),
            feed_v2_url: Some(self.url(V2)),
            architecture,
            nightly_feed_url: self.url(NIGHTLY),
            diri2_beta_feed_url: Some(self.url(BETA)),
            releases_host: self.server.host.clone(),
            mirror: None,
            current_version: Version::parse(current).expect("version"),
            bundle: home.join("updater-fixture.app"),
            cache_dir: home.join("updates"),
            installed_signature: SignatureInfo::default(),
        };
        Updater::with_http(
            config,
            test_http(&self.server.cacert),
            Duration::from_millis(500),
        )
    }

    /// What a Mac running `current` is offered, and what it is told it lacks.
    fn offer(
        &self,
        architecture: bundle::Architecture,
        current: &str,
        channel: UpdateChannel,
    ) -> (Option<String>, Option<String>) {
        let updater = self.updater(architecture, current, Path::new("/nonexistent"));
        updater.set_channel(channel);
        let offered = updater.check(None).expect("the check answers");
        (
            offered.map(|release| release.version),
            updater.needs_apple_silicon(),
        )
    }
}

const ARM_ONLY: Option<&[&str]> = Some(&["arm64"]);
const UNIVERSAL: Option<&[&str]> = Some(&["arm64", "x86_64"]);

fn some(version: &str) -> Option<String> {
    Some(version.to_owned())
}

#[test]
fn the_second_feed_offers_each_cpu_what_it_can_run() {
    use UpdateChannel::Stable;
    use bundle::Architecture::{Arm64, X86_64};
    let github = GitHub::new();
    github.feed(V1, &[("0.12.0", None)]);
    github.feed(V2, &[("+2.0.0", ARM_ONLY), ("0.12.1", UNIVERSAL)]);
    assert_eq!(github.offer(Arm64, "0.12.0", Stable), (some("2.0.0"), None));
    assert_eq!(
        github.offer(X86_64, "0.12.0", Stable),
        (some("0.12.1"), some("2.0.0"))
    );
    assert_eq!(
        github.offer(X86_64, "0.12.1", Stable),
        (None, some("2.0.0"))
    );
    let intel = github.updater(X86_64, "0.12.0", Path::new("/nonexistent"));
    let listed: Vec<_> = intel.available_releases().expect("the version picker");
    assert_eq!(listed.len(), 1);
    assert!(intel.release("2.0.0").expect("lookup").is_none());
}

#[test]
fn a_missing_second_feed_falls_back_to_the_first_without_an_error() {
    use UpdateChannel::Stable;
    use bundle::Architecture::{Arm64, X86_64};
    let github = GitHub::new();
    github.feed(V1, &[("0.12.1", None)]);
    for cpu in [Arm64, X86_64] {
        assert_eq!(github.offer(cpu, "0.12.0", Stable), (some("0.12.1"), None));
        assert_eq!(github.offer(cpu, "0.12.1", Stable), (None, None));
    }
    // Should an arm64-only row ever reach the first feed, the fallback still
    // does not hand it to an Intel Mac.
    github.feed(V1, &[("2.0.0", ARM_ONLY), ("0.12.1", None)]);
    assert_eq!(github.offer(X86_64, "0.12.0", Stable).0, some("0.12.1"));
}

#[test]
fn only_a_missing_second_feed_falls_back() {
    let github = GitHub::new();
    github.feed(V1, &[("0.12.1", None)]);
    let check = || {
        github
            .updater(
                bundle::Architecture::Arm64,
                "0.12.0",
                Path::new("/nonexistent"),
            )
            .check(None)
    };
    github.serve(V2, 503, b"");
    assert!(matches!(check(), Err(UpdateError::Network { .. })));
    github.serve(V2, 200, b"{");
    assert!(matches!(check(), Err(UpdateError::Feed(_))));
}

#[test]
fn a_mirror_without_the_second_feed_still_serves_the_first() {
    // GitHub is blocked and the mirror predates appcast-v2.json.
    let mirror = GitHub::new();
    let answer = |path: &str, status: u16, body: &str| {
        let response = format!(
            "HTTP/1.0 {status} X\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        std::fs::write(mirror.root.path().join(path), response).expect("response");
    };
    answer("appcast-v2.json", 404, "");
    answer("appcast.json", 200, &feed_json(&github_url(REFUSING_HOST)));
    let mut config = mirror
        .updater(
            bundle::Architecture::Arm64,
            "0.12.0",
            Path::new("/nonexistent"),
        )
        .config
        .clone();
    config.feed_url = format!("https://{REFUSING_HOST}/appcast.json");
    config.feed_v2_url = Some(format!("https://{REFUSING_HOST}/appcast-v2.json"));
    config.mirror = Mirror::new(&mirror.server.host);
    let updater = Updater::with_http(
        config,
        test_http(&mirror.server.cacert),
        Duration::from_millis(500),
    );
    let release = updater.check(None).expect("check").expect("offer");
    assert_eq!(release.version, "1.9.9");
}

#[test]
fn a_nightly_moves_to_a_newer_major_only_on_a_cpu_that_runs_it() {
    use UpdateChannel::Nightly;
    use bundle::Architecture::{Arm64, X86_64};
    const OLD: &str = "0.12.1-nightly.202612100417";
    const NEW: &str = "0.12.1-nightly.202612110417";
    let github = GitHub::new();
    github.feed(NIGHTLY, &[(NEW, None)]);
    // No second feed yet: nightlies go on as they always have.
    assert_eq!(github.offer(Arm64, OLD, Nightly), (some(NEW), None));

    github.feed(V2, &[("+2.0.0", ARM_ONLY), ("0.12.1", UNIVERSAL)]);
    assert_eq!(github.offer(Arm64, OLD, Nightly), (some("2.0.0"), None));
    assert_eq!(
        github.offer(X86_64, OLD, Nightly),
        (some(NEW), some("2.0.0"))
    );
    assert_eq!(
        github.offer(X86_64, NEW, Nightly).0,
        None,
        "a stable release of the same major stays off the nightly channel"
    );
    // The last nightly feed ends in a stable build, so nobody is left behind.
    github.feed(NIGHTLY, &[("0.12.1", UNIVERSAL), (NEW, None)]);
    assert_eq!(github.offer(X86_64, NEW, Nightly).0, some("0.12.1"));
}

/// The promise of the Diri 2 beta: only people who picked it are offered it.
#[test]
fn diri_2_is_offered_to_its_own_channel_and_nobody_else() {
    use UpdateChannel::{Diri2Beta, Nightly, Stable};
    use bundle::Architecture::{Arm64, X86_64};
    const NIGHT: &str = "0.12.1-nightly.202612110417";
    let github = GitHub::new();
    github.feed(V1, &[("0.12.0", None)]);
    github.feed(V2, &[("0.12.0", UNIVERSAL)]);
    github.feed(NIGHTLY, &[(NIGHT, None)]);
    let offered = |cpu, current, channel| github.offer(cpu, current, channel).0;

    // Nothing published yet: the channel is the stable one.
    assert_eq!(offered(Arm64, "0.12.0", Diri2Beta), None);
    assert_eq!(offered(Arm64, "0.11.6", Diri2Beta), some("0.12.0"));

    github.feed(BETA, &[("2.0.1", UNIVERSAL), ("2.0.0", ARM_ONLY)]);
    assert_eq!(offered(Arm64, "0.12.0", Diri2Beta), some("2.0.1"));
    assert_eq!(offered(X86_64, "0.12.0", Diri2Beta), some("2.0.1"));
    for cpu in [Arm64, X86_64] {
        assert_eq!(offered(cpu, "0.12.0", Stable), None);
        assert_eq!(offered(cpu, NIGHT, Nightly), None);
        let stable = github.updater(cpu, "0.12.0", Path::new("/nonexistent"));
        let listed = stable.available_releases().expect("the version picker");
        assert!(listed.iter().all(|release| !release.is_successor()));
        assert!(stable.release("2.0.1").expect("lookup").is_none());
    }

    // The same rows put in the wrong feeds still move nobody.
    github.feed(V1, &[("2.0.1", UNIVERSAL), ("0.12.0", None)]);
    github.feed(V2, &[("2.0.1", UNIVERSAL), ("0.12.0", UNIVERSAL)]);
    github.feed(NIGHTLY, &[("2.0.1", UNIVERSAL), (NIGHT, None)]);
    assert_eq!(offered(Arm64, "0.12.0", Stable), None);
    assert_eq!(offered(Arm64, NIGHT, Nightly), None);
    github.serve(V2, 404, b"");
    assert_eq!(offered(Arm64, "0.12.0", Stable), None);
    github.feed(V1, &[("0.12.0", None)]);

    // Only its own app comes from its feed, never a nightly or a Diri 1 build.
    github.feed(
        BETA,
        &[("2.1.0-nightly.202612110417", None), ("0.99.0", None)],
    );
    assert_eq!(offered(Arm64, "0.12.0", Diri2Beta), None);

    // Withdrawn.
    github.serve(BETA, 200, br#"{"feed_version":1,"releases":[]}"#);
    assert_eq!(offered(Arm64, "0.12.0", Diri2Beta), None);
    // Unreachable is not "up to date".
    github.serve(BETA, 503, b"");
    let updater = github.updater(Arm64, "0.12.0", Path::new("/nonexistent"));
    updater.set_channel(Diri2Beta);
    assert!(matches!(
        updater.check(None),
        Err(UpdateError::Network { .. })
    ));
}

/// A `.app` whose executable is called `executable`, ad-hoc signed. Never run
/// or open one: macOS would assess it and may put an alert on the screen.
fn fake_app(path: &Path, version: &str, executable: &str) {
    let contents = path.join("Contents");
    std::fs::create_dir_all(contents.join("MacOS")).expect("layout");
    std::fs::write(
        contents.join("Info.plist"),
        format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.dirijor.diri.updater-test</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>{executable}</string>
<key>CFBundleShortVersionString</key><string>{version}</string>
</dict></plist>"#
        ),
    )
    .expect("plist");
    std::fs::copy("/usr/bin/true", contents.join("MacOS").join(executable)).expect("binary");
    let signed = Command::new("/usr/bin/codesign")
        .args(["--force", "--sign", "-"])
        .arg(path)
        .output()
        .expect("codesign runs");
    assert!(signed.status.success(), "{signed:?}");
}

/// 0.12 updating into its successor: another program, with another executable
/// name, that only Apple silicon runs. Everything but the Developer ID check
/// and the relaunch is the shipped path.
#[test]
fn a_release_becomes_its_arm64_only_successor_end_to_end() {
    let github = GitHub::new();
    let home = tempfile::tempdir().expect("home");
    let installed = home.path().join("updater-fixture.app");
    fake_app(&installed, "0.12.0", "diri");

    let built = tempfile::tempdir().expect("build");
    let successor = built.path().join("updater-successor.app");
    fake_app(&successor, "2.0.0", "diri-odin");
    let zip = built.path().join("diri-2.0.0-arm64.zip");
    let status = Command::new("/usr/bin/ditto")
        .args(["-c", "-k", "--keepParent"])
        .arg(&successor)
        .arg(&zip)
        .status()
        .expect("ditto");
    assert!(status.success());
    let bytes = std::fs::read(&zip).expect("zip");
    let asset = "download/v2.0.0/diri-2.0.0-arm64.zip";
    github.serve(asset, 200, &bytes);
    github.feed(V1, &[("0.12.0", None)]);
    let feed = serde_json::json!({ "feed_version": 1, "releases": [{
        "version": "2.0.0",
        "url": github.url(asset),
        "size": bytes.len(),
        "sha256": sha256(&bytes),
        "minimum_system_version": "15.0",
        "architectures": ["arm64"],
    }]});
    github.serve(BETA, 200, feed.to_string().as_bytes());

    let intel = github.updater(bundle::Architecture::X86_64, "0.12.0", home.path());
    intel.set_channel(UpdateChannel::Diri2Beta);
    assert!(intel.check(None).expect("check").is_none());

    let updater = github.updater(bundle::Architecture::Arm64, "0.12.0", home.path());
    assert!(
        updater.check(None).expect("check").is_none(),
        "not asked for"
    );
    updater.set_channel(UpdateChannel::Diri2Beta);
    let release = updater.check(None).expect("check").expect("2.0.0");
    let archive = updater.download(&release, |_| {}).expect("download");
    let staged = install::unpack(&archive, &home.path().join("staged")).expect("unpack");
    verify_staged_version(&staged, &release).expect("the promised version");
    assert!(
        matches!(
            updater.stage(&release, &archive),
            Err(UpdateError::NotUpdatable(_) | UpdateError::Signature(_))
        ),
        "an ad-hoc build is still refused"
    );

    let mut gone = Command::new("/usr/bin/true").spawn().expect("spawn");
    gone.wait().expect("reap");
    let script = install::installer_script(gone.id(), &staged, &installed, true)
        .replace("/usr/bin/open", "echo relaunched");
    let output = Command::new("/bin/sh")
        .args(["-c", &script])
        .output()
        .expect("sh");
    assert!(output.status.success(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("relaunched"));

    let executables = |app: &Path| -> Vec<_> {
        std::fs::read_dir(app.join("Contents/MacOS"))
            .expect("MacOS")
            .map(|entry| entry.expect("entry").file_name())
            .collect()
    };
    let previous = install::previous_bundle(&installed);
    assert_eq!(executables(&installed), ["diri-odin"]);
    assert_eq!(executables(&previous), ["diri"], "the way back");
    assert!(codesign::signature_of(&previous).is_ok(), "still whole");

    updater.discard_previous();
    assert!(!previous.exists() && installed.exists());
}

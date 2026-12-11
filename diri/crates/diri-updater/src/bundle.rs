//! Finding — and judging — the `.app` this process is running out of.

use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Command;

use crate::error::{Result, UpdateError};
use crate::version::Version;

/// Walks `…/diri.app/Contents/MacOS/diri` back up to `…/diri.app`.
///
/// Returns `None` for a bare `cargo run` binary, which is the signal that this
/// build has nothing to update.
pub fn enclosing_bundle(executable: &Path) -> Option<PathBuf> {
    let macos = executable.parent()?;
    let contents = macos.parent()?;
    let app = contents.parent()?;
    (macos.file_name()? == "MacOS"
        && contents.file_name()? == "Contents"
        && app.extension()? == "app")
        .then(|| app.to_path_buf())
}

pub fn running_bundle() -> Option<PathBuf> {
    let executable = std::env::current_exe().ok()?;
    // Resolve symlinks first: a bundle reached through one would otherwise be
    // swapped at the link's location rather than the real app's.
    let executable = executable.canonicalize().unwrap_or(executable);
    enclosing_bundle(&executable)
}

/// macOS version of this machine, for the feed's `minimum_system_version`.
///
/// Falls back to `0.0.0` when `sw_vers` is unavailable, which makes every
/// release with a floor ineligible — the safe direction to fail.
#[cfg(not(windows))]
pub fn system_version() -> Version {
    Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| Version::parse(String::from_utf8_lossy(&output.stdout).trim()))
        .unwrap_or_default()
}

/// A CPU a macOS build can run on, named as the feed names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Architecture {
    Arm64,
    X86_64,
}

impl Architecture {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Arm64 => "arm64",
            Self::X86_64 => "x86_64",
        }
    }

    /// This machine's CPU, not the slice of diri that is running: on an Apple
    /// silicon Mac `hw.optional.arm64` is 1 for a Rosetta process too, while
    /// `uname -m` and the build target both say `x86_64` there. Intel Macs do
    /// not have the key. A failed read counts as Intel, which withholds
    /// arm64-only builds rather than offering one that cannot start.
    pub fn of_this_machine() -> Self {
        if cfg!(target_arch = "aarch64") {
            return Self::Arm64;
        }
        #[cfg(target_os = "macos")]
        if let Ok(output) = Command::new("/usr/sbin/sysctl")
            .args(["-n", "hw.optional.arm64"])
            .output()
        {
            return Self::from_sysctl(output.status.success(), &output.stdout);
        }
        Self::X86_64
    }

    #[cfg(any(target_os = "macos", test))]
    fn from_sysctl(succeeded: bool, value: &[u8]) -> Self {
        if succeeded && value.trim_ascii() == b"1" {
            Self::Arm64
        } else {
            Self::X86_64
        }
    }
}

/// The swap renames the bundle aside and unpacks its replacement next to it,
/// so the permission that matters is write on the *containing directory*, not
/// on the bundle. An app in `/Applications` on a machine where the user is not
/// an admin fails here, before anything has been downloaded.
pub fn ensure_writable(bundle: &Path) -> Result<()> {
    let parent = bundle
        .parent()
        .ok_or_else(|| UpdateError::NotWritable(format!("{} has no parent", bundle.display())))?;
    if directory_is_writable(parent) {
        return Ok(());
    }
    Err(UpdateError::NotWritable(format!(
        "{} is not writable by this user",
        parent.display()
    )))
}

/// Probes by creating a file rather than reading the mode bits: ownership,
/// ACLs, and a read-only mount all make a `drwxr-xr-x` directory unwritable,
/// and only the attempt distinguishes them.
fn directory_is_writable(directory: &Path) -> bool {
    let probe = directory.join(format!(".diri-update-probe-{}", std::process::id()));
    match std::fs::File::create(&probe) {
        Ok(_) => {
            let _ = std::fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

#[cfg(windows)]
pub fn system_version() -> Version {
    // RtlGetVersion reports the OS build independently of compatibility mode.
    #[repr(C)]
    struct OsVersion {
        size: u32,
        major: u32,
        minor: u32,
        build: u32,
        platform: u32,
        service_pack: [u16; 128],
    }
    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn RtlGetVersion(version: *mut OsVersion) -> i32;
    }
    let mut version: OsVersion = unsafe { std::mem::zeroed() };
    version.size = size_of::<OsVersion>() as u32;
    if unsafe { RtlGetVersion(&mut version) } >= 0 {
        Version::new(version.major, version.minor, version.build)
    } else {
        Version::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_app_above_a_bundled_executable() {
        let bundle = enclosing_bundle(Path::new("/Applications/diri.app/Contents/MacOS/diri"));
        assert_eq!(bundle, Some(PathBuf::from("/Applications/diri.app")));
    }

    #[test]
    fn a_bare_binary_has_no_bundle() {
        assert!(
            enclosing_bundle(Path::new("/Users/giga/fun/dirijor/diri/target/debug/diri")).is_none()
        );
        assert!(enclosing_bundle(Path::new("/usr/local/bin/diri")).is_none());
        // Right depth, wrong layout.
        assert!(enclosing_bundle(Path::new("/opt/diri/Contents/MacOS/diri")).is_none());
    }

    #[test]
    fn only_a_clear_yes_counts_as_apple_silicon() {
        assert_eq!(Architecture::from_sysctl(true, b"1\n"), Architecture::Arm64);
        for (succeeded, value) in [
            (true, &b"0\n"[..]),
            (true, b""),
            (false, b""),
            (false, b"1"),
        ] {
            assert_eq!(
                Architecture::from_sysctl(succeeded, value),
                Architecture::X86_64
            );
        }
    }

    /// The key this relies on, read by an x86_64 process under Rosetta. Macs
    /// without Rosetta cannot run the check and skip it.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    #[test]
    fn a_rosetta_process_still_reads_apple_silicon() {
        let under_rosetta = |program: &str, arguments: &[&str]| {
            Command::new("/usr/bin/arch")
                .args(["-x86_64", program])
                .args(arguments)
                .output()
                .expect("arch runs")
        };
        let machine = under_rosetta("/usr/bin/uname", &["-m"]);
        if !machine.status.success() {
            eprintln!("skipped: Rosetta is not installed");
            return;
        }
        assert_eq!(machine.stdout.trim_ascii(), b"x86_64", "translated");
        let output = under_rosetta("/usr/sbin/sysctl", &["-n", "hw.optional.arm64"]);
        assert_eq!(
            Architecture::from_sysctl(output.status.success(), &output.stdout),
            Architecture::Arm64
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn reports_a_plausible_system_version() {
        // Guards the parse, not the value: any real macOS is well past 10.
        assert!(system_version() >= Version::new(10, 0, 0));
    }

    #[test]
    fn a_temp_directory_is_writable_and_a_system_one_is_not() {
        let directory = tempfile::tempdir().expect("temp dir");
        let bundle = directory.path().join("diri.app");
        std::fs::create_dir(&bundle).expect("create bundle");
        assert!(ensure_writable(&bundle).is_ok());
        assert!(ensure_writable(Path::new("/usr/lib/dyld")).is_err());
    }
}

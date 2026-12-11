//! What Diri 2 leaves for this app when someone goes back to it.
//!
//! Diri 2 never edits this app's state. It writes one file of its own,
//! `~/.diri-odin/hand-back.json`, each time it stops, listing the sessions
//! worth having here. The Engine takes a new one in once, at boot, and notes
//! that in its own ledger. Both files are versioned: an unknown version is
//! left alone rather than guessed at.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::DateMillis;

pub const VERSION: u32 = 1;
pub const FILE_NAME: &str = "hand-back.json";
/// The Engine's note of what it already took in, in its own state directory.
pub const LEDGER_FILE_NAME: &str = "diri2-hand-back.json";
/// Where to look instead of `~/.diri-odin`. Development builds and Engines on
/// a custom data directory look nowhere without it.
pub const ENV_DIR: &str = "DIRI2_STATE_DIR";
const MAX_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HandBack {
    pub version: u32,
    /// New for every write; the ledger remembers the last one taken in.
    pub id: String,
    #[serde(default)]
    pub written_at: f64,
    #[serde(default)]
    pub sessions: Vec<HandedSession>,
    /// This app's schedules the person turned off or deleted in Diri 2.
    #[serde(default)]
    pub schedules_off: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HandedSession {
    /// The record's id here, stable across hand-backs.
    pub id: String,
    /// The record of this app Diri 2 carried on, when it did not start here.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
    /// An Agent manifest id of this app, or `shell`.
    pub kind: String,
    pub cwd: String,
    /// The project folder, when `cwd` is not it (a worktree, a subfolder).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    pub title: String,
    /// The person gave it that title.
    pub named: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub conversation: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    pub created_at: f64,
    pub updated_at: f64,
    pub pinned: bool,
    pub archived: bool,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Ledger {
    pub version: u32,
    pub last_id: String,
    pub taken_at: DateMillis,
    /// Every session ever taken in, with the conversation it had then. One
    /// that is here but no longer in the table was deleted by the person.
    #[serde(default)]
    pub sessions: BTreeMap<String, Option<String>>,
}

/// Diri 2's data directory, or `None` where nothing may be taken from it.
pub fn source_dir(home: &Path) -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os(ENV_DIR).map(PathBuf::from) {
        return dir.is_absolute().then_some(dir);
    }
    let installed = std::env::current_exe()
        .and_then(|exe| exe.canonicalize())
        .is_ok_and(|exe| !crate::paths::in_cargo_profile(&exe));
    (installed && std::env::var_os(crate::paths::ENV_APP_SUPPORT).is_none())
        .then(|| home.join(".diri-odin"))
}

fn read_bounded(path: &Path) -> std::io::Result<Option<String>> {
    match std::fs::metadata(path) {
        Ok(facts) if facts.len() > MAX_BYTES => Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "file is too large",
        )),
        Ok(_) => std::fs::read_to_string(path).map(Some),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn invalid(error: impl std::fmt::Display) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, error.to_string())
}

/// The hand-back in `dir`: `None` when there is none.
pub fn read(dir: &Path) -> std::io::Result<Option<HandBack>> {
    let Some(text) = read_bounded(&dir.join(FILE_NAME))? else {
        return Ok(None);
    };
    let found: HandBack = serde_json::from_str(&text).map_err(invalid)?;
    if found.version != VERSION || found.id.is_empty() {
        return Err(invalid(format!("unknown version {}", found.version)));
    }
    Ok(Some(found))
}

pub fn read_ledger(state_dir: &Path) -> std::io::Result<Option<Ledger>> {
    let Some(text) = read_bounded(&state_dir.join(LEDGER_FILE_NAME))? else {
        return Ok(None);
    };
    let ledger: Ledger = serde_json::from_str(&text).map_err(invalid)?;
    if ledger.version != VERSION {
        return Err(invalid(format!("unknown version {}", ledger.version)));
    }
    Ok(Some(ledger))
}

/// Whether Diri 2's own background process answers. While it does, the
/// sessions and schedules are still its own.
pub fn successor_is_running(dir: &Path) -> bool {
    #[cfg(unix)]
    {
        std::os::unix::net::UnixStream::connect(dir.join("daemon.sock")).is_ok()
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
        false
    }
}

/// Whether an Engine started now would take something in. The app restarts a
/// running Engine for it, since the Engine only looks at boot.
pub fn is_pending(dir: &Path, state_dir: &Path) -> bool {
    let Ok(Some(found)) = read(dir) else {
        return false;
    };
    match read_ledger(state_dir) {
        Ok(ledger) => {
            ledger.is_none_or(|ledger| ledger.last_id != found.id) && !successor_is_running(dir)
        }
        Err(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_hand_back_is_pending_until_the_ledger_names_it() {
        let root = tempfile::tempdir().unwrap();
        let (dir, state) = (root.path().join("diri2"), root.path().join("state"));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::create_dir_all(&state).unwrap();
        assert!(!is_pending(&dir, &state), "nothing was handed back");

        let write = |text: &str| std::fs::write(dir.join(FILE_NAME), text).unwrap();
        write(
            r#"{"version":1,"id":"a","writtenAt":1,"later":true,"sessions":[{"id":"odin-x","new":1}]}"#,
        );
        assert_eq!(read(&dir).unwrap().unwrap().sessions[0].id, "odin-x");
        assert!(is_pending(&dir, &state));

        let ledger = Ledger {
            version: VERSION,
            last_id: "a".into(),
            taken_at: DateMillis(1.0),
            sessions: BTreeMap::new(),
        };
        let path = state.join(LEDGER_FILE_NAME);
        std::fs::write(&path, serde_json::to_string(&ledger).unwrap()).unwrap();
        assert!(!is_pending(&dir, &state));
        write(r#"{"version":1,"id":"b"}"#);
        assert!(is_pending(&dir, &state));

        // Nothing is taken from a file this build cannot read.
        for text in ["{", r#"{"version":2,"id":"c"}"#, r#"{"version":1,"id":""}"#] {
            write(text);
            assert!(read(&dir).is_err());
            assert!(!is_pending(&dir, &state));
        }
        write(r#"{"version":1,"id":"b"}"#);
        std::fs::write(&path, r#"{"version":9}"#).unwrap();
        assert!(!is_pending(&dir, &state), "a newer build's ledger");
    }

    #[cfg(unix)]
    #[test]
    fn nothing_is_pending_while_diri_2_still_runs() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join(FILE_NAME), r#"{"version":1,"id":"a"}"#).unwrap();
        assert!(is_pending(root.path(), root.path()));
        let listener =
            std::os::unix::net::UnixListener::bind(root.path().join("daemon.sock")).unwrap();
        assert!(!is_pending(root.path(), root.path()));
        drop(listener);
        assert!(is_pending(root.path(), root.path()), "a stale socket file");
    }
}

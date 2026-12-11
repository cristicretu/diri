//! The set of live sessions, and their persisted records.
//!
//! The registry is what a control channel talks to: spawn, list, write, kill.
//! It also owns the additive `{ version, projects, sessions }` persistence
//! envelope. Unknown project fields survive a read/write cycle.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use diri_proto::{
    AgentKind, DateMillis, ExitInfo, Resumability, SessionRecord, SessionStatus, TitleSource,
};
use serde::{Deserialize, Serialize};

use crate::detect::ManifestEngine;
use crate::history::CursorTranscriptTurn;
use crate::holder::{HolderClient, HolderManagerPaths, HolderPaths};
use crate::lifecycle::{LifecycleAction, LifecyclePlan, RecordTransitions};
use crate::session::{HolderConfig, RemoteAdoptSpec, Session, SessionSpec, SessionView};
use crate::state_file::JsonStateFile;
use crate::status::StatusSignal;

/// The Registry owns the Session lifecycle. A pin borrows that exact run
/// across a blocking write or grid walk. Termination, removal and mutable
/// reconnect wait for pins so a late write cannot reopen a reused socket.
pub(crate) struct RegisteredSession {
    session: Arc<Session>,
    access: Arc<parking_lot::RwLock<parking_lot::Mutex<()>>>,
}

pub(crate) struct SessionPin {
    // Release the Session before releasing the read guard: an exclusive
    // owner can then recover its unique mutable reference immediately.
    session: Arc<Session>,
    access: parking_lot::ArcRwLockReadGuard<parking_lot::RawRwLock, parking_lot::Mutex<()>>,
}

impl From<Session> for RegisteredSession {
    fn from(session: Session) -> Self {
        Self {
            session: Arc::new(session),
            access: Arc::default(),
        }
    }
}

impl RegisteredSession {
    fn pin(&self) -> SessionPin {
        SessionPin {
            session: Arc::clone(&self.session),
            access: self.access.read_arc(),
        }
    }
}

impl std::ops::Deref for RegisteredSession {
    type Target = Session;
    fn deref(&self) -> &Session {
        &self.session
    }
}

impl std::ops::DerefMut for RegisteredSession {
    fn deref_mut(&mut self) -> &mut Session {
        let _exclusive = self.access.write();
        Arc::get_mut(&mut self.session).expect("all session pins were released")
    }
}

impl Drop for RegisteredSession {
    fn drop(&mut self) {
        drop(self.access.write());
    }
}

impl SessionPin {
    /// Serialize a seed plus sink admission with a diff plus its recipients.
    pub(crate) fn publication(&self) -> parking_lot::MutexGuard<'_, ()> {
        self.access.lock()
    }
}

impl std::ops::Deref for SessionPin {
    type Target = Session;
    fn deref(&self) -> &Session {
        &self.session
    }
}

/// The versioned on-disk snapshot.
#[derive(Debug, Default, Deserialize, Serialize)]
pub struct PersistedState {
    pub version: i64,
    #[serde(default)]
    pub projects: Vec<serde_json::Value>,
    #[serde(default)]
    pub sessions: Vec<SessionRecord>,
}

/// What `load` reads: each session stays raw until it is decoded on its own,
/// so one record this build cannot read never takes the rest down with it.
#[derive(Deserialize)]
struct LoadedState {
    #[serde(default)]
    version: Option<serde_json::Value>,
    #[serde(default)]
    projects: Vec<serde_json::Value>,
    #[serde(default)]
    sessions: Vec<serde_json::Value>,
}

impl PersistedState {
    /// Bumped only for a change an older build must not write over. Additive
    /// fields never bump it: [`RecordResidue`] carries them through.
    const VERSION: i64 = 1;

    #[cfg(test)]
    fn current(sessions: Vec<SessionRecord>, projects: Vec<serde_json::Value>) -> Self {
        Self {
            version: Self::VERSION,
            projects,
            sessions,
        }
    }
}

/// What this build lost decoding one session record: its object as read and
/// as this build re-encodes it. Kept only for records where the two differ,
/// typically fields (top-level or nested, such as inside `accountProfile`)
/// written by a newer build, so a downgrade cannot drop them on its next
/// persist. Lives beside the Registry, never in [`SessionRecord`], so nothing
/// reaches the control protocol.
#[derive(Debug)]
struct RecordResidue {
    raw: serde_json::Map<String, serde_json::Value>,
    known: serde_json::Map<String, serde_json::Value>,
}

impl RecordResidue {
    /// `None` when re-encoding the decoded record reproduces `raw` exactly.
    fn of(raw: &serde_json::Value, record: &SessionRecord) -> Option<Self> {
        let serde_json::Value::Object(raw) = raw else {
            return None;
        };
        let serde_json::Value::Object(known) = serde_json::to_value(record).ok()? else {
            return None;
        };
        (raw != &known).then(|| Self {
            raw: raw.clone(),
            known,
        })
    }

    /// Folds what this build cannot represent back into `current`, the
    /// record as it is about to be written. A field this build does not know
    /// is kept unless `current` now sets it; a known field whose value is
    /// unchanged since load is written as originally read, which keeps
    /// unknown fields nested inside it. A known field this build changed or
    /// cleared is written as it is now, so nested unknowns tied to the old
    /// value (another account's profile) never attach to the new one.
    fn merge_into(&self, current: &mut serde_json::Map<String, serde_json::Value>) {
        for (key, raw) in &self.raw {
            match (self.known.get(key), current.get(key)) {
                (None, None) => {
                    current.insert(key.clone(), raw.clone());
                }
                (Some(known), Some(now)) if known == now && known != raw => {
                    current.insert(key.clone(), raw.clone());
                }
                _ => {}
            }
        }
    }
}

/// The `sessions` section, folded with live state and sorted by id, streamed
/// one record at a time instead of cloning the whole table first.
struct PersistedRecords<'a>(&'a Registry);

impl Serialize for PersistedRecords<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeSeq;
        let registry = self.0;
        let mut ids: Vec<&String> = registry.records.keys().collect();
        ids.sort();
        let mut sequence =
            serializer.serialize_seq(Some(ids.len() + registry.unreadable_records.len()))?;
        for id in ids {
            let mut record = registry.records[id].clone();
            registry.fold_live(&mut record);
            match registry.record_residue.get(id) {
                None => sequence.serialize_element(&record)?,
                Some(residue) => {
                    let serde_json::Value::Object(mut value) =
                        serde_json::to_value(&record).map_err(serde::ser::Error::custom)?
                    else {
                        return Err(serde::ser::Error::custom("record is not an object"));
                    };
                    residue.merge_into(&mut value);
                    sequence.serialize_element(&value)?;
                }
            }
        }
        for record in &registry.unreadable_records {
            sequence.serialize_element(record)?;
        }
        sequence.end()
    }
}

/// A Registry snapshot serialized under the Registry lock, committed later.
pub(crate) struct PersistBatch {
    file: JsonStateFile,
    sequence: u64,
    sections: Vec<(&'static str, Box<serde_json::value::RawValue>)>,
}

impl PersistBatch {
    pub(crate) fn commit(self) -> std::io::Result<()> {
        self.file
            .commit_sections("registry", self.sequence, self.sections)
    }
}

pub struct Registry {
    engine: Arc<ManifestEngine>,
    sessions: HashMap<String, RegisteredSession>,
    pending_launches: std::collections::HashSet<String>,
    /// Records for sessions that are no longer live but still listed.
    records: HashMap<String, SessionRecord>,
    /// Project records are kept as additive JSON so fields outside the
    /// Engine's minimal id/root/name model survive persistence.
    projects: Vec<serde_json::Value>,
    /// Sessions the user closed, newest last — the "reopen closed tab" stack.
    recently_closed: Vec<SessionRecord>,
    state_file: JsonStateFile,
    /// Test-only fault injection: the next `persist_now` fails as a full
    /// disk would, after any lifecycle work before it already ran.
    #[cfg(test)]
    pub(crate) fail_next_persist: bool,
    /// Owner-only directory of immutable completed-terminal artifacts.
    completed_dir: PathBuf,
    /// Runs already bound on disk, so the watcher writes each binding once.
    bound_runs: HashMap<String, (diri_proto::process::ProcessIdentity, u64)>,
    /// Captures taken from Sessions that left the table (explicit Stop),
    /// waiting for the watcher to publish them off the lock.
    pending_publications: Vec<CompletedPublication>,
    /// Minimal per-session state used only to rediscover surviving local
    /// Holders when the global Registry file is unavailable.
    recovery_root: PathBuf,
    /// Trailing-edge persistence: a mutation inside the debounce window marks
    /// dirty instead of rewriting the whole file (mark-seen fires on every
    /// tab switch), and the flusher or the next persist call writes it out.
    dirty: bool,
    last_persist: Option<std::time::Instant>,
    /// Orders prepared snapshots so one committed after releasing the
    /// Registry lock can never replace a newer one on disk.
    persist_sequence: u64,
    /// Session records this build could not decode (typically written by a
    /// newer one). They are kept verbatim and written back on every persist,
    /// so a downgrade or an older build running side by side can never
    /// delete them; the build that understands them picks them up again.
    unreadable_records: Vec<serde_json::Value>,
    /// Fields of readable records that this build could not decode, by
    /// session id; merged back on every persist. See [`RecordResidue`].
    record_residue: HashMap<String, RecordResidue>,
    /// The state file's `version` when a newer build wrote it. Its format may
    /// not be additive, so this build serves what it read but never writes
    /// the file: every persist fails with `ErrorKind::Unsupported`.
    newer_state_version: Option<i64>,
    state_watcher: Option<Arc<crate::events::StateWake>>,
    cursor_title_refresh_at: Option<std::time::Instant>,
    native_title_refresh_at: Option<std::time::Instant>,
    /// Attach connections showing a completed run's retained terminal, by
    /// session id. Such a connection is read-only and swallows input, so a
    /// Session installed under that id closes it and the client reattaches
    /// to the live run instead of typing into the dead one.
    completed_views: HashMap<String, Vec<(u64, diri_platform::ipc::UnixStream)>>,
    /// The grid size a client last gave any session. A new session whose
    /// caller named no size is launched at this one rather than waiting for
    /// its own pane to report: a window's panes share its geometry, and a
    /// size that turns out wrong reaches the child as an ordinary resize.
    last_client_size: Option<(u16, u16)>,
}

/// Immutable input for a Cursor provider-store scan. The events watcher builds
/// these while holding the Registry lock, then performs filesystem I/O after
/// releasing it.
pub(crate) struct CursorRefreshRequest {
    id: String,
    cwd: String,
    agent_session_id: Option<String>,
    created_at: DateMillis,
    updated_at: DateMillis,
    claimed: HashSet<String>,
}

pub(crate) struct CursorRefreshResult {
    request: CursorRefreshRequest,
    conversation: Option<crate::history::CursorConversation>,
    turn: Option<(CursorTranscriptTurn, u64)>,
}

/// Immutable input for a local provider-title refresh. Like Cursor metadata,
/// provider file/database reads happen after releasing the Registry lock.
pub(crate) struct NativeTitleRefreshRequest {
    account_profile: Option<diri_proto::AgentAccountProfile>,
    id: String,
    kind: AgentKind,
    cwd: String,
    agent_session_id: String,
    transcript_path: Option<String>,
}

pub(crate) struct NativeTitleRefreshResult {
    request: NativeTitleRefreshRequest,
    title: Option<crate::history::ProviderTitle>,
}

/// How long consecutive persists coalesce. Matches the Swift daemon's
/// `PersistenceStore` debounce.
const PERSIST_DEBOUNCE: std::time::Duration = std::time::Duration::from_millis(500);

impl Drop for Registry {
    fn drop(&mut self) {
        // A deferred persist must not die with the process: embedders without
        // a flusher thread (tests, short-lived tools) still land their state.
        let _ = self.flush_dirty();
    }
}

/// Flushes deferred persists on a short cadence. One per daemon, next to the
/// events watcher.
///
/// The snapshot is serialized under the Registry lock, but the file write and
/// its fsync happen after the lock is released, so control requests never
/// queue behind a background flush's disk I/O.
pub fn spawn_persist_flusher(
    registry: Arc<std::sync::Mutex<Registry>>,
    stop: Arc<std::sync::atomic::AtomicBool>,
) -> std::thread::JoinHandle<()> {
    std::thread::Builder::new()
        .name("diri-persist-flusher".into())
        .spawn(move || {
            while !stop.load(std::sync::atomic::Ordering::SeqCst) {
                std::thread::sleep(PERSIST_DEBOUNCE);
                let batch = {
                    let Ok(mut registry) = registry.lock() else {
                        break;
                    };
                    registry.take_dirty_batch()
                };
                if let Some(batch) = batch
                    && batch.commit().is_err()
                    && let Ok(mut registry) = registry.lock()
                {
                    // Retry on the next tick with whatever is current then.
                    registry.dirty = true;
                }
            }
        })
        .expect("spawn persist flusher")
}

impl Registry {
    pub fn new(engine: Arc<ManifestEngine>, state_file: impl Into<PathBuf>) -> Self {
        let state_path = state_file.into();
        let recovery_root = state_path
            .parent()
            .map(|parent| parent.join(diri_proto::paths::SESSION_RECOVERY_DIR_NAME))
            .unwrap_or_else(|| PathBuf::from(diri_proto::paths::SESSION_RECOVERY_DIR_NAME));
        let completed_dir = state_path
            .parent()
            .map(|parent| parent.join(COMPLETED_TERMINALS_DIR_NAME))
            .unwrap_or_else(|| PathBuf::from(COMPLETED_TERMINALS_DIR_NAME));
        Self {
            engine,
            sessions: HashMap::new(),
            pending_launches: std::collections::HashSet::new(),
            records: HashMap::new(),
            projects: Vec::new(),
            recently_closed: Vec::new(),
            state_file: JsonStateFile::new(state_path),
            #[cfg(test)]
            fail_next_persist: false,
            completed_dir,
            bound_runs: HashMap::new(),
            pending_publications: Vec::new(),
            recovery_root,
            dirty: false,
            last_persist: None,
            persist_sequence: 0,
            unreadable_records: Vec::new(),
            record_residue: HashMap::new(),
            newer_state_version: None,
            completed_views: HashMap::new(),
            state_watcher: None,
            cursor_title_refresh_at: None,
            native_title_refresh_at: None,
            last_client_size: None,
        }
    }

    /// Records a grid size a client asked a session's PTY to take.
    pub fn note_client_size(&mut self, cols: u16, rows: u16) {
        if cols >= 2 && rows >= 2 {
            self.last_client_size = Some((cols, rows));
        }
    }

    /// The grid size a client last asked any session to take, if one has.
    pub fn last_client_size(&self) -> Option<(u16, u16)> {
        self.last_client_size
    }

    /// Loads a persisted state file.
    ///
    /// A file that exists but will not parse is quarantined rather than
    /// ignored: treating it as a fresh install would make the next write
    /// overwrite every session record the user had.
    pub fn load(&mut self) -> std::io::Result<usize> {
        let home = diri_platform::home_dir()
            .map(|p| p.into_os_string())
            .map(PathBuf::from);
        self.load_with_home(home.as_deref())
    }

    fn load_with_home(&mut self, home: Option<&Path>) -> std::io::Result<usize> {
        let document = match self.state_file.read() {
            Ok(Some(document)) => document,
            Ok(None) => return Ok(0),
            Err(error) if error.kind() == std::io::ErrorKind::InvalidData => {
                let quarantine = self.quarantine_state_file();
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!(
                        "state file did not parse ({error}); quarantined at {}",
                        quarantine.display()
                    ),
                ));
            }
            Err(error) => return Err(error),
        };
        match serde_json::from_value::<LoadedState>(serde_json::Value::Object(document)) {
            Ok(state) => {
                self.newer_state_version = state
                    .version
                    .as_ref()
                    .and_then(serde_json::Value::as_i64)
                    .filter(|version| *version > PersistedState::VERSION);
                if let Some(version) = self.newer_state_version {
                    eprintln!(
                        "diri-engine: state file version {version} is newer than this build's {}; \
                         serving it read-only",
                        PersistedState::VERSION
                    );
                }
                let mut sessions = Vec::with_capacity(state.sessions.len());
                self.unreadable_records.clear();
                self.record_residue.clear();
                for raw in state.sessions {
                    match serde_json::from_value::<SessionRecord>(raw.clone()) {
                        Ok(record) => {
                            if let Some(residue) = RecordResidue::of(&raw, &record) {
                                self.record_residue.insert(record.id.0.clone(), residue);
                            }
                            sessions.push(record);
                        }
                        Err(error) => {
                            let id = raw.get("id").and_then(|id| id.as_str()).unwrap_or("?");
                            eprintln!(
                                "diri-engine: keeping unreadable session record {id} verbatim: {error}"
                            );
                            self.unreadable_records.push(raw);
                        }
                    }
                }
                self.projects = state.projects;
                let project_roots = self
                    .projects
                    .iter()
                    .filter_map(|project| {
                        Some((
                            project.get("id")?.as_str()?.to_owned(),
                            project.get("root")?.as_str()?.to_owned(),
                        ))
                    })
                    .collect::<HashMap<_, _>>();
                let mut locations = Vec::with_capacity(sessions.len());
                let mut repaired = Vec::new();
                let mut stray_worktree_projects = HashSet::new();
                for mut record in sessions {
                    if let Some(home) = home
                        && repair_codex_conversation(&mut record, home)
                    {
                        repaired.push(record.id.0.clone());
                    }
                    record.remote_connection = None;
                    // Progress is a live report; whatever reported it is gone
                    // or will report again.
                    record.terminal_progress = None;
                    // Likewise the foreground job: the next fold reads it again.
                    record.foreground_program = None;
                    // And the Agent's background shells: it reports them
                    // again with its next hook.
                    record.background_shells = None;
                    repair_persisted_agent_title(&mut record);
                    // Resolve the owning project before repairing its
                    // location namespace. In particular, a linked worktree's
                    // cwd is not its first-level project root.
                    let mut project_root = project_roots
                        .get(&record.project_id.0)
                        .cloned()
                        .unwrap_or_else(|| record.cwd.clone());
                    if let Some(checkout) = remote_worktree_checkout(&record, &project_root) {
                        stray_worktree_projects.insert(record.project_id.0.clone());
                        project_root = checkout;
                    }
                    record.project_id = session_project_id(&project_root, record.host.as_deref());
                    locations.push((project_root, record.host.clone()));
                    self.records.insert(record.id.0.clone(), record);
                }
                for (root, host) in locations {
                    self.ensure_session_project(&root, host.as_deref());
                }
                if !stray_worktree_projects.is_empty() {
                    let owned = self
                        .records
                        .values()
                        .map(|record| record.project_id.0.clone())
                        .collect::<HashSet<_>>();
                    self.projects.retain(|project| {
                        project
                            .get("id")
                            .and_then(|id| id.as_str())
                            .is_none_or(|id| {
                                !stray_worktree_projects.contains(id) || owned.contains(id)
                            })
                    });
                    self.persist_repair()?;
                }
                if let Some(home) = home {
                    repaired.extend(self.identify_unbound_codex(home));
                }
                self.seed_completed_runs();
                if !repaired.is_empty() {
                    self.persist_repair()?;
                    for id in repaired {
                        self.write_recovery_capsule(&self.records[&id])?;
                    }
                }
                Ok(self.records.len())
            }
            Err(error) => {
                let quarantine = self.quarantine_state_file();
                Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    format!(
                        "state file did not parse ({error}); quarantined at {}",
                        quarantine.display()
                    ),
                ))
            }
        }
    }

    /// Persists a load-time repair. A read-only (newer) state file keeps the
    /// repair in memory only: loading must still succeed.
    fn persist_repair(&mut self) -> std::io::Result<()> {
        if self.newer_state_version.is_some() {
            return Ok(());
        }
        self.persist_now()
    }

    /// Moves an unreadable state file aside without replacing an earlier
    /// quarantine: each one may be the only copy of a whole fleet.
    fn quarantine_state_file(&self) -> PathBuf {
        let path = self.state_file.path();
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_millis());
        let mut quarantine = path.with_extension("json.corrupt");
        let mut attempt = 0;
        while quarantine.exists() {
            attempt += 1;
            quarantine = path.with_extension(format!("json.corrupt.{stamp}.{attempt}"));
        }
        let _ = std::fs::rename(path, &quarantine);
        quarantine
    }

    /// Persists the current state — immediately when the last write is older
    /// than the debounce window, otherwise by marking dirty for the flusher
    /// ([`spawn_persist_flusher`]) or the next call to pick up. Serializing
    /// and atomically rewriting every record used to happen on every single
    /// mutation, including each tab switch's mark-seen.
    pub fn persist(&mut self) -> std::io::Result<()> {
        if let Some(last) = self.last_persist
            && last.elapsed() < PERSIST_DEBOUNCE
        {
            self.dirty = true;
            return Ok(());
        }
        self.persist_now()
    }

    /// Commits the latest state before the daemon acknowledges a shutdown.
    ///
    /// Shutdown is a durability boundary, not another debounced mutation: the
    /// process may exit immediately after the acknowledgement, so neither the
    /// background flusher nor [`Drop`] is guaranteed to run. Always write the
    /// current snapshot synchronously, even when a recent persist would
    /// normally be deferred.
    pub fn persist_for_shutdown(&mut self) -> std::io::Result<()> {
        self.persist_now()
    }

    /// Schedules a persist for the flusher without touching the disk on the
    /// caller's thread. For state whose loss in a crash is harmless (which
    /// tab was last looked at); anything a reply promises uses
    /// [`persist_now`](Self::persist_now).
    pub fn persist_deferred(&mut self) {
        self.dirty = true;
    }

    /// Take a due write for an ordinary spawn. Commit it after dropping the
    /// registry lock. The section sequence rejects stale writes if a later
    /// mutation reaches disk first.
    pub(crate) fn take_spawn_persist(&mut self) -> Option<PersistBatch> {
        self.dirty = true;
        if self
            .last_persist
            .is_some_and(|last| last.elapsed() < PERSIST_DEBOUNCE)
        {
            return None;
        }
        self.take_dirty_batch()
    }

    /// Writes out a deferred persist, if one is pending.
    pub fn flush_dirty(&mut self) -> std::io::Result<()> {
        if !self.dirty {
            return Ok(());
        }
        self.persist_now()
    }

    /// Writes the current state atomically and synchronously. Returns only
    /// after the file is fsynced and renamed into place, or after confirming
    /// the file already holds byte-identical sections.
    pub(crate) fn persist_now(&mut self) -> std::io::Result<()> {
        #[cfg(test)]
        if std::mem::take(&mut self.fail_next_persist) {
            return Err(std::io::Error::from(std::io::ErrorKind::StorageFull));
        }
        self.prepare_persist()?.commit()?;
        self.dirty = false;
        self.last_persist = Some(std::time::Instant::now());
        Ok(())
    }

    /// Serializes a pending persist and marks it taken, for a caller that
    /// commits it after releasing the Registry lock.
    fn take_dirty_batch(&mut self) -> Option<PersistBatch> {
        if !self.dirty {
            return None;
        }
        let batch = self.prepare_persist().ok()?;
        self.dirty = false;
        self.last_persist = Some(std::time::Instant::now());
        Some(batch)
    }

    /// Serializes the Registry's owned sections straight to JSON text: no
    /// intermediate value tree and no copy of the whole record table.
    fn prepare_persist(&mut self) -> std::io::Result<PersistBatch> {
        if let Some(version) = self.newer_state_version {
            return Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                format!(
                    "state file version {version} is newer than this build's {}; \
                     not writing it",
                    PersistedState::VERSION
                ),
            ));
        }
        let sessions = serde_json::value::to_raw_value(&PersistedRecords(self))?;
        let projects = serde_json::value::to_raw_value(&self.projects)?;
        let version = serde_json::value::to_raw_value(&PersistedState::VERSION)?;
        self.persist_sequence += 1;
        Ok(PersistBatch {
            file: self.state_file.clone(),
            sequence: self.persist_sequence,
            sections: vec![
                ("version", version),
                ("projects", projects),
                ("sessions", sessions),
            ],
        })
    }

    /// Adds (or replaces) a record without a live session — restores,
    /// imports, and tests use this; live sessions come from [`spawn`].
    ///
    /// [`spawn`]: Registry::spawn
    pub fn insert_record(&mut self, record: SessionRecord) {
        self.records.insert(record.id.0.clone(), record);
    }

    /// Every session id something in this Registry still stands behind:
    /// persisted records, live or launching sessions, and the in-memory
    /// "reopen closed" stack. The startup orphan sweep keeps these ids' files.
    pub fn referenced_session_ids(&self) -> std::collections::HashSet<String> {
        self.records
            .keys()
            .chain(self.sessions.keys())
            .chain(self.pending_launches.iter())
            .cloned()
            .chain(
                self.recently_closed
                    .iter()
                    .map(|record| record.id.0.clone()),
            )
            // A record this build cannot read still owns its holder, logs and
            // recovery capsule; sweeping them would lose it after all.
            .chain(self.unreadable_records.iter().filter_map(|record| {
                record
                    .get("id")
                    .and_then(|id| id.as_str())
                    .map(str::to_owned)
            }))
            .collect()
    }

    /// The `sessions/` directory holding each session's recovery files.
    pub fn recovery_root(&self) -> &Path {
        &self.recovery_root
    }

    /// Exact directory exported to this session's hook/notify process.
    pub fn recovery_directory(&self, id: &str) -> PathBuf {
        self.recovery_root.join(id)
    }

    fn recovery_store(&self, id: &str) -> diri_proto::recovery::SessionRecoveryStore {
        diri_proto::recovery::SessionRecoveryStore::new(self.recovery_directory(id))
    }

    fn write_recovery_capsule(&self, record: &SessionRecord) -> std::io::Result<()> {
        if record.host.is_some() {
            return Ok(());
        }
        self.recovery_store(&record.id.0).write_capsule(
            &diri_proto::recovery::SessionRecoveryCapsule {
                account_profile: record.account_profile.clone(),
                version: diri_proto::recovery::SessionRecoveryCapsule::VERSION,
                session_id: record.id.clone(),
                manifest_id: record.kind.id().to_owned(),
                cwd: record.cwd.clone(),
                created_at: record.created_at,
                agent_session_id: record.agent_session_id.clone(),
                transcript_path: record.transcript_path.clone(),
            },
        )
    }

    /// Starts a session and takes ownership of it.
    pub fn spawn(&mut self, spec: SessionSpec, record: SessionRecord) -> std::io::Result<String> {
        let id = spec.id.clone();
        if self.sessions.contains_key(&id) || self.pending_launches.contains(&id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "session already has an owner or pending launch",
            ));
        }
        let recoverable = spec.holder.is_some() && record.host.is_none();
        if recoverable {
            self.write_recovery_capsule(&record)?;
        }
        let session = match Session::spawn(spec, Arc::clone(&self.engine)) {
            Ok(session) => session,
            Err(error) => {
                if recoverable {
                    let _ = self.recovery_store(&id).remove_owned_files();
                }
                return Err(error);
            }
        };
        self.records.insert(id.clone(), record);
        self.insert_session(id.clone(), session);
        self.close_completed_views(&id);
        self.bind_completed_run(&id);
        Ok(id)
    }

    /// Re-learns which retained runs the loaded records bind, so retention
    /// after a restart keeps every artifact a record can still read.
    fn seed_completed_runs(&mut self) {
        let ids: Vec<String> = self
            .records
            .values()
            .filter(|record| record.host.is_none())
            .map(|record| record.id.0.clone())
            .collect();
        for id in ids {
            if let Ok(Some(key)) =
                self.recovery_store(&id)
                    .read_completed_run::<crate::completed_terminal::CompletedRunKey>()
            {
                self.bound_runs.insert(id, key.run());
            }
        }
    }

    /// Everything retention must keep: the artifact of every run a current
    /// local record binds. Apply it after releasing the Registry.
    pub fn completed_retention(&self) -> CompletedRetention {
        let keep = self
            .bound_runs
            .iter()
            .filter_map(|(id, &(child, epoch_offset))| {
                let record = self.records.get(id)?;
                crate::completed_terminal::CompletedRunKey::bind(record, child, epoch_offset)
                    .ok()?
                    .artifact_name()
                    .ok()
            })
            .collect();
        CompletedRetention {
            directory: self.completed_dir.clone(),
            keep,
        }
    }

    /// Records, once per verified run, which child birth and Holder epoch a
    /// local record belongs to, so its completed terminal can be found after
    /// this Engine is gone. A launch whose Holder never reported a verified
    /// identity is left unbound: its output stays explicitly unavailable.
    fn bind_completed_run(&mut self, id: &str) {
        let Some(session) = self.sessions.get(id) else {
            return;
        };
        let Some((child, epoch_offset)) = session.holder_run() else {
            return;
        };
        if self.bound_runs.get(id) == Some(&(child, epoch_offset)) {
            return;
        }
        let Some(record) = self.records.get(id) else {
            return;
        };
        let Ok(key) = crate::completed_terminal::CompletedRunKey::bind(record, child, epoch_offset)
        else {
            return;
        };
        if self.recovery_store(id).write_completed_run(&key).is_ok() {
            self.bound_runs.insert(id.to_owned(), (child, epoch_offset));
        }
    }

    /// Local sessions whose wrapped agent exited asking to be started again
    /// (Codex after updating itself). Each request is returned once.
    pub fn take_relaunch_requests(&self) -> Vec<String> {
        self.sessions
            .iter()
            .filter(|(_, session)| session.take_relaunch_request())
            .map(|(id, _)| id.clone())
            .collect()
    }

    /// Final terminals of held children that exited since the last call, with
    /// everything needed to publish them. Storage happens after the lock is
    /// released; an unbound run is not published.
    pub fn take_completed_publications(&mut self) -> Vec<CompletedPublication> {
        let mut publications = std::mem::take(&mut self.pending_publications);
        let ids: Vec<String> = self
            .sessions
            .iter()
            .filter(|(_, session)| session.view().exited)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            let Some(session) = self.sessions.get(&id) else {
                continue;
            };
            // The capture is one-shot. A fast exit can land before the Holder
            // reports its identity; taking the capture first drops it.
            let Some(run) = session.holder_run() else {
                continue;
            };
            let Some(capture) = session.take_completed_capture() else {
                continue;
            };
            // Publish against the folded record so its status carries the
            // exit the watcher is about to persist, not a stale Working.
            let folded = self.record(&id);
            if let Some(folded) = folded
                && let Some(stored) = self.records.get_mut(&id)
            {
                stored.status = folded.status;
            }
            if let Some(publication) = self.publication_for(&id, capture, run) {
                publications.push(publication);
            }
        }
        publications
    }

    /// The retained run of a completed local record that no live Session
    /// backs. The caller loads it after releasing the Registry and must
    /// revalidate the record afterwards; a live, remote or unbound record
    /// has no completed terminal to read.
    pub fn completed_run(&self, id: &str) -> Option<CompletedRunHandle> {
        if self.sessions.contains_key(id) || self.pending_launches.contains(id) {
            return None;
        }
        let record = self.records.get(id)?;
        if record.host.is_some() || !matches!(record.status, SessionStatus::Exited(_)) {
            return None;
        }
        let key: crate::completed_terminal::CompletedRunKey = match self.bound_runs.get(id) {
            Some(&(child, epoch_offset)) => {
                crate::completed_terminal::CompletedRunKey::bind(record, child, epoch_offset)
                    .ok()?
            }
            None => self
                .recovery_store(id)
                .read_completed_run()
                .ok()
                .flatten()?,
        };
        Some(CompletedRunHandle {
            directory: self.completed_dir.clone(),
            record: record.clone(),
            key,
        })
    }

    /// Tracks a connection seeded from [`Self::completed_run`] until it ends
    /// or a live Session takes the id. Call under the same lock as the
    /// `completed_run` lookup, so no launch can slip in between.
    pub(crate) fn watch_completed_view(
        &mut self,
        id: &str,
        view: u64,
        stream: diri_platform::ipc::UnixStream,
    ) {
        self.completed_views
            .entry(id.to_owned())
            .or_default()
            .push((view, stream));
    }

    pub(crate) fn forget_completed_view(&mut self, id: &str, view: u64) {
        if let Some(views) = self.completed_views.get_mut(id) {
            views.retain(|(watched, _)| *watched != view);
            if views.is_empty() {
                self.completed_views.remove(id);
            }
        }
    }

    /// The id is live again (resume, relaunch, adoption): end every
    /// connection still showing its completed run. The client sees an
    /// ordinary drop and reattaches to the live Session.
    fn close_completed_views(&mut self, id: &str) {
        for (_, stream) in self.completed_views.remove(id).unwrap_or_default() {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }

    pub(crate) fn reserve_launch(&mut self, id: &str, new_record: bool) -> std::io::Result<()> {
        if self.sessions.contains_key(id)
            || self.pending_launches.contains(id)
            || (new_record == self.records.contains_key(id))
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "session cannot be launched in its current state",
            ));
        }
        self.pending_launches.insert(id.to_owned());
        Ok(())
    }

    pub(crate) fn release_launch(&mut self, id: &str) {
        self.pending_launches.remove(id);
    }

    /// Installs a session constructed outside the Registry. The control server's
    /// per-session operation guard owns resume/fork/stop serialization.
    pub(crate) fn install_session(
        &mut self,
        session: Session,
        record: Option<SessionRecord>,
    ) -> Result<(), Box<Session>> {
        let id = session.id().to_owned();
        if self.sessions.contains_key(&id) || (record.is_none() && !self.records.contains_key(&id))
        {
            return Err(Box::new(session));
        }
        if let Some(record) = record {
            self.records.insert(id.clone(), record);
        } else if let Some(record) = self.records.get_mut(&id) {
            record.mark_starting(DateMillis::from(std::time::SystemTime::now()));
        }
        self.insert_session(id.clone(), session);
        self.close_completed_views(&id);
        Ok(())
    }

    pub(crate) fn preflight_lifecycle(&self, id: &str) -> std::io::Result<()> {
        self.records.get(id).ok_or_else(|| not_found(id))?;
        self.state_file.verify_editable()
    }

    /// Detaches only the incarnation that actually completed its stop. The
    /// caller drops the returned Session outside the Registry (pump join).
    pub(crate) fn finish_remote_stop(
        &mut self,
        id: &str,
        stop: &crate::session::RemoteStop,
        exit: crate::pty::Exit,
    ) -> Option<RegisteredSession> {
        if !self
            .sessions
            .get(id)
            .is_some_and(|session| stop.matches(session))
        {
            return None;
        }
        let session = self.sessions.remove(id);
        // The pump join happens outside the Registry. End any borrow of
        // this run before a same-ID replacement can be admitted.
        if let Some(session) = &session {
            drop(session.access.write());
        }
        self.record_exit(id, exit);
        session
    }

    fn record_exit(&mut self, id: &str, exit: crate::pty::Exit) {
        if let Some(record) = self.records.get_mut(id) {
            record.mark_exited(diri_proto::ExitInfo {
                reason: match exit {
                    crate::pty::Exit::Signal(_) => diri_proto::ExitReason::Signaled,
                    crate::pty::Exit::Code(_) => diri_proto::ExitReason::Exited,
                },
                code: match exit {
                    crate::pty::Exit::Code(code) => Some(code),
                    _ => None,
                },
                signal: match exit {
                    crate::pty::Exit::Signal(signal) => Some(signal),
                    _ => None,
                },
                system_restart: false,
                interrupted: false,
            });
        }
    }

    pub fn adopt_remote(
        &mut self,
        spec: SessionSpec,
        remote: RemoteAdoptSpec,
    ) -> std::io::Result<String> {
        let id = spec.id.clone();
        if !self.records.contains_key(&id) {
            return Err(not_found(&id));
        }
        if self.sessions.contains_key(&id) || self.pending_launches.contains(&id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "session already has an owner or pending launch",
            ));
        }
        let initial_status = self
            .records
            .get(&id)
            .filter(|record| !matches!(record.status, SessionStatus::Exited(_)))
            .map(|record| (record.status.clone(), record.needs_input.clone()));
        let session = Session::adopt_remote_with_status(
            spec,
            remote,
            Arc::clone(&self.engine),
            initial_status,
        )?;
        self.insert_session(id.clone(), session);
        self.close_completed_views(&id);
        Ok(id)
    }

    /// Adopts every still-live holder-owned session found under
    /// `holder.holders_dir` that has a persisted record. Call after [`load`]:
    /// this is what makes sessions survive a daemon restart — or the switch
    /// from the Swift daemon to this one.
    ///
    /// Returns the ids adopted. Local sessions whose holder did not survive
    /// are reconciled to `Exited` by [`reap_orphans`], so a record can never
    /// go on claiming a status only a live holder could report.
    ///
    /// [`load`]: Registry::load
    /// [`reap_orphans`]: Registry::reap_orphans
    pub fn restore(&mut self, holder: &HolderConfig, logs_dir: &Path) -> Vec<String> {
        let records_before = self.records.len();
        let (adopted, stale) = self.adopt_live_holders(holder, logs_dir);
        self.reap_orphans(stale, crate::boot::boot_time());
        if self.records.len() > records_before {
            let _ = self.persist_now();
        }
        adopted
    }

    /// Marks every local record that no live session backs as exited.
    ///
    /// A record's status is a live holder's claim about a process. When the
    /// machine dies, the holders die with it and nothing is left to retract
    /// the claim — so `load` hands back records still saying `Working`, and
    /// every consumer reads them as running: the app dials a socket that will
    /// never answer and retries "Reconnecting terminal…" forever, offering no
    /// Resume because the conversation still looks live. Retract the claim
    /// here, once, on the only pass that knows which holders answered.
    ///
    /// Remote (`host`-bound) sessions are none of this pass's business: their
    /// authenticated Holders live on another machine and outlive both this
    /// daemon and this Mac, so their records stay untouched.
    #[cfg(test)]
    pub(crate) fn reap_orphans_for_test(&mut self) {
        self.reap_orphans(0, None);
    }

    /// `stale` counts holder sockets that were still on disk but refused:
    /// holders that were killed, as opposed to a reboot, which clears them.
    ///
    /// `boot` is when this machine booted. A record nothing has touched since
    /// then describes a process from an earlier boot: the computer
    /// restarting ended it, not Diri, and the exit says so. Every run this
    /// boot stamps its record (spawn, resume, status), so a lost session
    /// that did live this boot was ended by a Diri restart.
    fn reap_orphans(&mut self, stale: usize, boot: Option<DateMillis>) {
        let orphaned: Vec<String> = self
            .records
            .values()
            .filter(|record| record.host.is_none())
            // A note never had a process, so there is no claim to retract.
            .filter(|record| !record.is_note())
            .filter(|record| !matches!(record.status, SessionStatus::Exited(_)))
            .filter(|record| !self.sessions.contains_key(&record.id.0))
            .map(|record| record.id.0.clone())
            .collect();
        if orphaned.is_empty() {
            return;
        }
        let mut rebooted = 0_usize;
        for id in &orphaned {
            if let Some(record) = self.records.get_mut(id) {
                let system_restart = boot.is_some_and(|boot| predates_boot(record, boot));
                rebooted += usize::from(system_restart);
                diri_telemetry::event!(
                    "session.lost",
                    session = diri_telemetry::id(id),
                    agent = diri_telemetry::id(record.kind.id()),
                    conv = record.agent_session_id.as_deref().map(diri_telemetry::id),
                    status = crate::telemetry::status_name(&record.status),
                );
                record.mark_exited(ExitInfo::restart(system_restart));
            }
        }
        diri_telemetry::warn_event!(
            "engine.holders_lost",
            count = orphaned.len(),
            stale = stale,
            rebooted = rebooted,
        );
        let _ = self.persist();
    }

    /// Adopts the holders that are still answering. See [`restore`].
    ///
    /// [`restore`]: Registry::restore
    /// Returns the adopted session ids and how many sockets refused.
    fn adopt_live_holders(
        &mut self,
        holder: &HolderConfig,
        logs_dir: &Path,
    ) -> (Vec<String>, usize) {
        let holders_dir = HolderPaths::new(&holder.holders_dir, "probe").directory;
        let Ok(entries) = std::fs::read_dir(&holders_dir) else {
            return (Vec::new(), 0);
        };
        let holder_session_ids: Vec<String> = entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| {
                path.extension()
                    .is_some_and(|extension| extension == "sock")
                    && !HolderManagerPaths::is_manager_socket(path)
            })
            .filter_map(|path| {
                path.file_stem()
                    .and_then(|stem| stem.to_str())
                    .map(str::to_string)
            })
            .collect();

        let mut adopted = Vec::new();
        let mut stale = 0;
        for session_id in holder_session_ids {
            if self.sessions.contains_key(&session_id) {
                continue;
            }
            let paths = HolderPaths::new(&holder.holders_dir, &session_id);
            let client = HolderClient::new(paths.socket());
            let stat = match client.stat() {
                Ok(stat) => stat,
                Err(error) => {
                    eprintln!("diri-engine: holder recovery {session_id}: stat failed: {error}");
                    diri_telemetry::warn_event!(
                        "holder.adopt_failed",
                        session = diri_telemetry::id(&session_id),
                        stage = "stat",
                        kind = crate::telemetry::holder_error_kind(&error),
                    );
                    stale += 1;
                    continue;
                }
            };
            if !stat.alive {
                continue;
            }
            let recovered_from_capsule = if !self.records.contains_key(&session_id) {
                let Ok(Some(capsule)) = self.recovery_store(&session_id).read_capsule() else {
                    continue;
                };
                if capsule.version != diri_proto::recovery::SessionRecoveryCapsule::VERSION
                    || capsule.session_id.0 != session_id
                    || !Path::new(&capsule.cwd).is_absolute()
                    || self.engine.manifest(&capsule.manifest_id).is_none()
                {
                    continue;
                }
                let mut recovered = recovered_record(capsule);
                if let Some(home) = diri_platform::home_dir().map(|p| p.into_os_string()) {
                    repair_codex_conversation(&mut recovered, Path::new(&home));
                }
                self.ensure_session_project(&recovered.cwd, None);
                self.records.insert(session_id.clone(), recovered);
                true
            } else {
                false
            };
            let Some(record) = self.records.get(&session_id) else {
                continue;
            };
            let manifest_id = record.kind.id().to_string();
            let record_status = record.status.clone();
            let record_needs_input = record.needs_input.clone();
            let record_hibernated = record.hibernation.is_some();
            let record_updated_at = record.updated_at.0;
            let spec = SessionSpec {
                id: session_id.clone(),
                // The holder owns the real spec; this one only shapes the
                // emulator until stat's dimensions overwrite it in `adopt`.
                pty: crate::pty::PtySpec::new(Vec::new(), record.cwd.clone()),
                manifest_id: manifest_id.clone(),
                authority: crate::session::authority_for(&manifest_id, &self.engine),
                logs_dir: logs_dir.to_path_buf(),
                holder: Some(holder.clone()),
                remote: None,
                defer_launch: false,
            };
            let seeded = (!matches!(record_status, SessionStatus::Exited(_)))
                .then(|| (record_status.clone(), record_needs_input.clone()));
            let was_hibernated = record_hibernated;
            match Session::adopt_with_status(spec, holder, &stat, Arc::clone(&self.engine), seeded)
            {
                Ok(session) => {
                    if was_hibernated {
                        let _ = session.set_hibernated(true);
                    }
                    self.insert_session(session_id.clone(), session);
                    self.close_completed_views(&session_id);
                    self.bind_completed_run(&session_id);
                    if let Ok(Some(seed)) = self.recovery_store(&session_id).read_activity()
                        && (recovered_from_capsule
                            || seed.occurred_at_ms as f64 >= record_updated_at)
                        && let Some((signal, metadata)) = crate::hooks::parse_activity_seed(&seed)
                    {
                        let home = diri_platform::home_dir()
                            .map(|p| p.to_string_lossy().into_owned())
                            .ok_or(std::env::VarError::NotPresent)
                            .ok();
                        let accepted = self
                            .accept_hook_metadata(
                                &session_id,
                                &metadata,
                                home.as_deref().map(Path::new),
                            )
                            .is_some();
                        if accepted
                            && let Some(session) = self.sessions.get(&session_id)
                            && session
                                .view()
                                .attention_state
                                .as_ref()
                                .and_then(|state| state.observed_at)
                                .is_none_or(|observed| seed.occurred_at_ms as f64 > observed.0)
                        {
                            session.feed_identified_signal(signal, metadata.identity.clone());
                        }
                    }
                    diri_telemetry::debug_event!(
                        "session.adopted",
                        session = diri_telemetry::id(&session_id),
                        agent = diri_telemetry::id(&manifest_id),
                        hibernated = was_hibernated,
                        from_capsule = recovered_from_capsule,
                    );
                    adopted.push(session_id);
                }
                Err(error) => {
                    eprintln!(
                        "diri-engine: holder recovery {session_id}: adoption failed: {error}"
                    );
                    diri_telemetry::error_event!(
                        "holder.adopt_failed",
                        session = diri_telemetry::id(&session_id),
                        stage = "adopt",
                        io = diri_telemetry::io_error(&error),
                    );
                    continue;
                }
            }
        }
        (adopted, stale)
    }

    /// The manifest engine these sessions were started with.
    pub fn engine(&self) -> Arc<ManifestEngine> {
        Arc::clone(&self.engine)
    }

    pub(crate) fn reconnect_remote(
        &mut self,
        id: &str,
        owner: &crate::session::RemoteReconnect,
        inspected: diri_proto::remote_pty::RemoteProcessState,
    ) -> std::io::Result<(bool, bool)> {
        let session = self.sessions.get_mut(id).ok_or_else(|| not_found(id))?;
        if !owner.matches(session) {
            return Err(std::io::Error::other(
                "session owner changed during reconnect",
            ));
        }
        session.restart_failed_remote(Arc::clone(&self.engine), inspected)
    }

    pub(crate) fn page_out_on_app_disconnect(&self) {
        for session in self.sessions.values() {
            session.request_idle_history_page_out();
        }
    }

    pub fn get(&self, id: &str) -> Option<&Session> {
        self.sessions.get(id).map(|session| &**session)
    }

    pub(crate) fn pin(&self, id: &str) -> Option<SessionPin> {
        self.sessions.get(id).map(RegisteredSession::pin)
    }

    /// Local terminals answer color queries from `palette` from now on; see
    /// [`Session::apply_terminal_palette`].
    pub fn apply_terminal_palette(&self, palette: Option<diri_proto::TerminalPalette>) {
        for session in self.sessions.values() {
            session.apply_terminal_palette(palette);
        }
    }

    /// Whether `id` is a note Session: a record with no process or terminal.
    pub fn is_note(&self, id: &str) -> bool {
        self.records.get(id).is_some_and(SessionRecord::is_note)
    }

    pub fn views(&self) -> Vec<SessionView> {
        let mut views: Vec<_> = self.sessions.values().map(|s| s.view()).collect();
        views.sort_by(|a, b| a.id.cmp(&b.id));
        views
    }

    /// Session records with live status and a provisional Agent-provided PTY
    /// title folded in. Structured titles persisted by hooks remain
    /// authoritative; the PTY fallback exists for Agents without hooks.
    pub fn records(&self) -> Vec<SessionRecord> {
        let mut records: Vec<SessionRecord> = self.records.values().cloned().collect();
        for record in &mut records {
            self.fold_live(record);
        }
        records.sort_by(|a, b| a.id.0.cmp(&b.id.0));
        records
    }

    /// The records a resource sweep can act on: those with a live session,
    /// and hibernated ones, whose frozen trees still hold memory. Exited and
    /// archived records own no processes, and they are most of a long-lived
    /// table — [`Registry::records`] clones and folds every one of them.
    pub fn governed_records(&self) -> Vec<SessionRecord> {
        let mut records: Vec<SessionRecord> = self
            .records
            .values()
            .filter(|record| {
                record.hibernation.is_some() || self.sessions.contains_key(&record.id.0)
            })
            .cloned()
            .collect();
        for record in &mut records {
            self.fold_live(record);
        }
        records.sort_by(|a, b| a.id.0.cmp(&b.id.0));
        records
    }

    /// One record with live status folded in, without cloning the whole table.
    pub fn record(&self, id: &str) -> Option<SessionRecord> {
        let mut record = self.records.get(id)?.clone();
        self.fold_live(&mut record);
        Some(record)
    }

    /// Folds what only the live session knows into a stored record: its real
    /// status and Agent-provided title, and the resumability that follows
    /// from that status.
    fn fold_live(&self, record: &mut SessionRecord) {
        if let Some(session) = self.sessions.get(&record.id.0) {
            fold_session_view(record, &session.view());
        }
        fold_record_lifecycle(&self.engine, record);
    }

    pub(crate) fn state_wake(&mut self) -> Arc<crate::events::StateWake> {
        Arc::clone(self.state_watcher.get_or_insert_with(|| {
            let wake = Arc::new(crate::events::StateWake::default());
            for session in self.sessions.values() {
                session.set_state_watcher(&wake);
            }
            wake
        }))
    }

    fn insert_session(&mut self, id: String, session: impl Into<RegisteredSession>) {
        let session = session.into();
        if let Some(watcher) = &self.state_watcher {
            session.set_state_watcher(watcher);
            watcher.notify();
        }
        self.sessions.insert(id, session);
    }

    pub fn take_notifications(&self, id: &str) -> Vec<diri_terminal_state::TerminalNotification> {
        self.sessions
            .get(id)
            .map(|session| session.take_notifications())
            .unwrap_or_default()
    }

    pub fn take_clipboard(&self, id: &str) -> Option<String> {
        self.sessions.get(id)?.take_clipboard()
    }

    /// The sessions whose program rang the bell since the last call.
    pub fn take_bells(&self) -> Vec<String> {
        self.sessions
            .iter()
            .filter(|(_, session)| session.take_bell())
            .map(|(id, _)| id.clone())
            .collect()
    }

    pub fn changed_since(
        &mut self,
        published: &mut HashMap<String, u64>,
    ) -> Vec<(String, SessionRecord)> {
        published.retain(|id, _| self.sessions.contains_key(id));
        let mut changed = Vec::new();
        let changed_views = self
            .sessions
            .iter()
            .filter_map(|(id, session)| {
                let version = session.state_version();
                (published.get(id) != Some(&version)).then(|| {
                    (
                        id.clone(),
                        version,
                        session.view(),
                        session.take_agent_ended(),
                    )
                })
            })
            .collect::<Vec<_>>();
        let mut persistence_changed = false;
        let mut exit_observed = false;
        for (id, version, view, agent_ended) in changed_views {
            published.insert(id.clone(), version);
            self.bind_completed_run(&id);
            if let Some(record) = self.records.get_mut(&id) {
                // Final exit facts must reach disk even when no title or
                // Agent-turn timestamp changes (for example, a quiet shell
                // command that exits). Keep transient status changes out of
                // this persistence trigger to preserve the existing cadence.
                let previous_exit = match &record.status {
                    SessionStatus::Exited(exit) => Some(exit.clone()),
                    _ => None,
                };
                let previous_persisted = (
                    record.title.clone(),
                    record.title_source,
                    record.last_turn_completed_at,
                    record.terminal_cwd.clone(),
                );
                fold_session_view(record, &view);
                if agent_ended {
                    // The Agent took its background shells with it; no hook
                    // will say so when it was killed rather than quit.
                    record.background_shells = None;
                }
                fold_record_lifecycle(&self.engine, record);
                let exit_changed = match &record.status {
                    SessionStatus::Exited(exit) => previous_exit.as_ref() != Some(exit),
                    _ => false,
                };
                let record_persistence_changed = exit_changed
                    || previous_persisted
                        != (
                            record.title.clone(),
                            record.title_source,
                            record.last_turn_completed_at,
                            // A terminal restarts where it was: a `cd` must
                            // reach disk even when the tab keeps its name.
                            record.terminal_cwd.clone(),
                        );
                if record_persistence_changed {
                    record.updated_at = DateMillis::from(std::time::SystemTime::now());
                    persistence_changed = true;
                    exit_observed |= exit_changed;
                }
                changed.push((id, record.clone()));
            }
        }
        if exit_observed {
            // An exit is a durability boundary like shutdown, not another
            // debounced mutation: it happens once per session and is the one
            // fact a restart cannot re-derive. Write it now instead of leaving
            // it to the flusher, whose debounce window is a crash window.
            if self.persist_now().is_err() {
                self.dirty = true;
            }
        } else if persistence_changed {
            self.dirty = true;
        }
        changed
    }

    /// Captures the local Cursor sessions due for a provider-store refresh.
    /// Filesystem work happens later, after the Registry lock is released.
    pub(crate) fn cursor_refresh_requests(&mut self) -> Vec<CursorRefreshRequest> {
        let now = std::time::Instant::now();
        if self.cursor_title_refresh_at.is_some_and(|previous| {
            now.duration_since(previous) < std::time::Duration::from_secs(1)
        }) {
            return Vec::new();
        }
        self.cursor_title_refresh_at = Some(now);
        let live = self
            .sessions
            .keys()
            .filter(|id| self.records.get(*id).is_some_and(is_local_cursor_record))
            .cloned()
            .collect::<Vec<_>>();
        live.into_iter()
            .filter_map(|id| {
                let record = self.records.get(&id)?;
                Some(CursorRefreshRequest {
                    claimed: self.claimed_agent_ids(Some(&id)),
                    agent_session_id: record.agent_session_id.clone(),
                    created_at: record.created_at,
                    updated_at: record.updated_at,
                    cwd: record.cwd.clone(),
                    id,
                })
            })
            .collect()
    }

    /// Applies provider-store results only if the same local Cursor session is
    /// still live. A respawn or hook identity update makes an in-flight scan
    /// stale and leaves it for the next one-second refresh.
    pub(crate) fn apply_cursor_refreshes(
        &mut self,
        refreshes: Vec<CursorRefreshResult>,
    ) -> Vec<(String, SessionRecord)> {
        let mut changed = Vec::new();
        for refresh in refreshes {
            let id = refresh.request.id;
            let current = self.records.get(&id).is_some_and(|record| {
                is_local_cursor_record(record)
                    && record.cwd == refresh.request.cwd
                    && record.created_at == refresh.request.created_at
                    && record.updated_at == refresh.request.updated_at
                    && record.agent_session_id == refresh.request.agent_session_id
            });
            if !current || !self.sessions.contains_key(&id) {
                continue;
            }
            let mut record_changed = false;
            if let Some(conversation) = refresh.conversation
                && let Some(record) = self.records.get_mut(&id)
                && apply_cursor_conversation(record, conversation)
            {
                record.updated_at = DateMillis::from(std::time::SystemTime::now());
                self.dirty = true;
                record_changed = true;
            }
            let mut status_changed = false;
            if let (Some(turn), Some(session)) = (refresh.turn, self.sessions.get(&id)) {
                let changed = |outcome: crate::status::ReducerOutcome| {
                    outcome.status_change.is_some() || outcome.turn_completed
                };
                status_changed = match turn {
                    (CursorTranscriptTurn::Working, bytes) => changed(
                        session.feed_signal(StatusSignal::CursorTranscriptWorking { bytes }),
                    ),
                    (CursorTranscriptTurn::Idle, bytes) => {
                        let idle =
                            session.feed_signal(StatusSignal::CursorTranscriptIdle { bytes });
                        let tick = session.feed_signal(StatusSignal::Tick);
                        changed(idle) || changed(tick)
                    }
                };
            }
            if !(record_changed || status_changed) {
                continue;
            }
            let Some(record) = self.records.get_mut(&id) else {
                continue;
            };
            if let Some(session) = self.sessions.get(&id) {
                fold_session_view(record, &session.view());
            }
            changed.push((id, record.clone()));
        }
        changed
    }

    /// Captures live local Claude/Codex sessions due for a native title read.
    /// The one-second bound mirrors provider title-generation cadence while
    /// keeping transcript/database I/O off the 150 ms state watcher path.
    pub(crate) fn native_title_refresh_requests(
        &mut self,
    ) -> Option<Vec<NativeTitleRefreshRequest>> {
        let now = std::time::Instant::now();
        if self.native_title_refresh_at.is_some_and(|previous| {
            now.duration_since(previous) < std::time::Duration::from_secs(1)
        }) {
            return None;
        }
        self.native_title_refresh_at = Some(now);
        Some(
            self.sessions
                .keys()
                .filter_map(|id| {
                    let record = self.records.get(id)?;
                    if record.host.is_some()
                        || !matches!(
                            record.kind.id(),
                            AgentKind::CLAUDE_CODE_ID | AgentKind::CODEX_ID
                        )
                        || !accepts_native_title(record.title_source)
                    {
                        return None;
                    }
                    Some(NativeTitleRefreshRequest {
                        account_profile: record.account_profile.clone(),
                        id: id.clone(),
                        kind: record.kind.clone(),
                        cwd: record.cwd.clone(),
                        agent_session_id: record.agent_session_id.clone()?,
                        transcript_path: record.transcript_path.clone(),
                    })
                })
                .collect(),
        )
    }

    /// Applies a title only if the request still describes the same live
    /// local conversation. Diri/user renames always remain authoritative.
    pub(crate) fn apply_native_title_refreshes(
        &mut self,
        refreshes: Vec<NativeTitleRefreshResult>,
    ) -> Vec<(String, SessionRecord)> {
        let mut changed = Vec::new();
        for refresh in refreshes {
            let request = refresh.request;
            if !self.sessions.contains_key(&request.id) {
                continue;
            }
            let Some(record) = self.records.get_mut(&request.id) else {
                continue;
            };
            if record.host.is_some()
                || record.kind != request.kind
                || record.cwd != request.cwd
                || record.agent_session_id.as_deref() != Some(&request.agent_session_id)
                || !accepts_native_title(record.title_source)
            {
                continue;
            }
            let Some(title) = refresh.title else {
                continue;
            };
            if !apply_provider_title(record, &title) {
                continue;
            }
            record.updated_at = DateMillis::from(std::time::SystemTime::now());
            self.dirty = true;
            changed.push((request.id, record.clone()));
        }
        changed
    }

    /// Ends a session but keeps its record, which is what archiving means here.
    pub fn terminate(
        &mut self,
        id: &str,
        grace: std::time::Duration,
    ) -> std::io::Result<Option<crate::pty::Exit>> {
        let Some(mut session) = self.sessions.remove(id) else {
            return Ok(None);
        };
        let exit = match session.terminate(grace) {
            Ok(exit) => exit,
            Err(error) => {
                // A failed stop must not orphan a surviving Holder or let a replacement
                // launch under the same identity (including account continuation).
                self.insert_session(id.to_owned(), session);
                return Err(error);
            }
        };
        self.record_exit(id, exit);
        // An explicit stop is a completion too: the pump captured the final
        // screen before confirming the exit, and this Session object is about
        // to be dropped, so the capture must leave with the Registry now.
        if let Some(capture) = session.take_completed_capture()
            && let Some(run) = session.holder_run()
            && let Some(publication) = self.publication_for(id, capture, run)
        {
            self.pending_publications.push(publication);
        }
        Ok(Some(exit))
    }

    /// Binds the run on disk if that has not happened yet and pairs the
    /// capture with the record it belongs to.
    fn publication_for(
        &mut self,
        id: &str,
        capture: crate::session::CompletedCapture,
        (child, epoch_offset): (diri_proto::process::ProcessIdentity, u64),
    ) -> Option<CompletedPublication> {
        let record = self
            .records
            .get(id)
            .filter(|record| record.host.is_none())?;
        let key =
            crate::completed_terminal::CompletedRunKey::bind(record, child, epoch_offset).ok()?;
        if self.bound_runs.get(id) != Some(&(child, epoch_offset)) {
            self.recovery_store(id).write_completed_run(&key).ok()?;
            self.bound_runs.insert(id.to_owned(), (child, epoch_offset));
        }
        Some(CompletedPublication {
            directory: self.completed_dir.clone(),
            record: record.clone(),
            key,
            capture,
        })
    }

    /// Drops a record entirely — the session is gone and not coming back.
    pub fn forget(&mut self, id: &str) {
        self.sessions.remove(id);
        self.records.remove(id);
    }

    /// Ends the session (if live), deletes its record AND its output log.
    /// This is the user closing a tab for good, not archiving.
    pub fn remove(&mut self, id: &str, logs_dir: &Path) -> std::io::Result<()> {
        let record = self.records.get(id).cloned().ok_or_else(|| not_found(id))?;
        let plan = LifecyclePlan::for_record(
            &record,
            LifecycleAction::Remove,
            DateMillis::from(std::time::SystemTime::now()),
        )?;
        self.state_file.verify_editable()?;
        if plan.terminate_live_session && self.sessions.contains_key(id) {
            self.terminate(id, std::time::Duration::from_millis(500))?;
        }
        // `terminate` killed the tree and stamped the exit on the stored
        // record; the pre-terminate clone still claims a live status with no
        // Session behind it, so a rollback (and reopen) must use this one.
        let record = self.records.remove(id).unwrap_or(record);
        if plan.retain_for_reopen {
            self.recently_closed.push(record.clone());
            if self.recently_closed.len() > 10 {
                self.recently_closed.remove(0);
            }
        }
        if let Err(error) = self.persist_now() {
            self.records.insert(id.to_owned(), record);
            self.recently_closed.retain(|closed| closed.id.0 != id);
            return Err(error);
        }
        if plan.delete_output_log {
            // The log, its screen checkpoint and the attention store all die
            // with the record; leaving the sidecars is how closed sessions
            // accumulated hundreds of MB.
            let _ = crate::session_files::remove_log_files(logs_dir, id);
        }
        // The retained terminal belongs to this record; nothing else may
        // find it once the binding below is gone, so remove it too.
        if let Some(key) = self
            .bound_runs
            .remove(id)
            .and_then(|(child, epoch)| {
                crate::completed_terminal::CompletedRunKey::bind(&record, child, epoch).ok()
            })
            .or_else(|| self.recovery_store(id).read_completed_run().ok().flatten())
            && let Ok(store) =
                crate::completed_terminal::CompletedTerminalStore::open(&self.completed_dir)
        {
            let _ = store.discard(&key);
        }
        let _ = self.recovery_store(id).remove_owned_files();
        Ok(())
    }

    /// Pops the most recently closed session whose folder still exists (a
    /// remote cwd can't be checked locally, so it always qualifies) and
    /// re-lists it. The caller drives the resume path from there.
    pub fn reopen_last_closed(&mut self) -> Option<SessionRecord> {
        while let Some(mut record) = self.recently_closed.pop() {
            if record.host.is_none() && !Path::new(&record.cwd).exists() {
                continue; // the folder is gone; try the next candidate
            }
            // The stack holds the record as it was before the close, so it
            // still claims its last live status. Nothing runs under it now;
            // re-listing it live would leave clients attaching to no PTY.
            if !record.is_note() {
                record.mark_ended(diri_proto::ExitInfo {
                    reason: diri_proto::ExitReason::Exited,
                    code: None,
                    signal: None,
                    system_restart: false,
                    interrupted: false,
                });
            }
            self.records.insert(record.id.0.clone(), record.clone());
            return Some(record);
        }
        None
    }

    /// Respawns a session under an EXISTING record — the resume path.
    pub fn respawn(&mut self, spec: SessionSpec) -> std::io::Result<()> {
        let id = spec.id.clone();
        if !self.records.contains_key(&id) {
            return Err(not_found(&id));
        }
        // Inserting over a live or launching session would drop its Session
        // without stopping it and orphan its Holder. Callers end the previous
        // incarnation first; if that failed, the respawn must not happen.
        if self.sessions.contains_key(&id) || self.pending_launches.contains(&id) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "session already has an owner or pending launch",
            ));
        }
        let record = self.records.get(&id).expect("checked above");
        let recoverable = spec.holder.is_some() && record.host.is_none();
        if recoverable {
            self.write_recovery_capsule(record)?;
        }
        let session = Session::spawn(spec, Arc::clone(&self.engine))?;
        self.insert_session(id.clone(), session);
        self.close_completed_views(&id);
        let record = self.records.get_mut(&id).expect("checked above");
        record.mark_starting(DateMillis::from(std::time::SystemTime::now()));
        Ok(())
    }

    /// SIGCONTs a hibernated session's tree, flushes any input queued while
    /// it was frozen, and clears the record. A no-op for sessions whose
    /// metadata and in-memory state both say awake, so hot input paths can
    /// call it unconditionally.
    pub fn wake_session(&mut self, id: &str) -> std::io::Result<()> {
        if !self.session_is_hibernated(id) {
            return Ok(());
        }
        self.ensure_session_awake(id)
    }

    pub(crate) fn session_is_hibernated(&self, id: &str) -> bool {
        self.records
            .get(id)
            .is_some_and(|record| record.hibernation.is_some())
            || self.get(id).is_some_and(Session::is_hibernated)
    }

    /// Reconciles a user-visible session with the OS process state even when
    /// its hibernation metadata is stale or missing. Fresh data-channel
    /// attaches call this once: SIGCONT is harmless for a running tree, and
    /// it repairs the otherwise permanent "live record, stopped process"
    /// state without putting a process-tree walk on every keystroke.
    pub fn ensure_session_awake(&mut self, id: &str) -> std::io::Result<()> {
        let known_hibernated = self.session_is_hibernated(id);
        if let Some(session) = self.sessions.get(id) {
            session.signal_tree(diri_platform::signals::SIGCONT)?;
            // Flush AFTER the CONT so the tree is drinking again.
            let _ = session.set_hibernated(false);
        }
        if known_hibernated {
            let info = self
                .records
                .get(id)
                .and_then(|record| record.hibernation.as_ref());
            diri_telemetry::event!(
                "session.wake",
                session = diri_telemetry::id(id),
                reason = info.map(|info| crate::telemetry::hibernation_reason_name(info.reason)),
                frozen_s = info.map(|info| {
                    let now = DateMillis::from(std::time::SystemTime::now()).0;
                    ((now - info.since.0) / 1000.0).max(0.0) as u64
                }),
            );
            self.set_hibernation(id, None);
        }
        Ok(())
    }

    /// Accept identity and status together: an inherited child callback must
    /// never complete the owning conversation, even when its metadata is ignored.
    pub fn apply_hook_report(
        &mut self,
        id: &str,
        signal: StatusSignal,
        meta: &crate::hooks::HookMetadata,
    ) -> bool {
        let home = diri_platform::home_dir()
            .map(|p| p.to_string_lossy().into_owned())
            .ok_or(std::env::VarError::NotPresent)
            .ok();
        let Some(changed) = self.accept_hook_metadata(id, meta, home.as_deref().map(Path::new))
        else {
            return false;
        };
        if let Some(session) = self.sessions.get(id) {
            session.feed_identified_signal(signal, meta.identity.clone());
        }
        changed
    }

    /// Folds identity a hook payload carried into the record: the agent-side
    /// conversation id (what makes resume possible), the live transcript path
    /// (it MOVES when the agent enters a worktree), a first-prompt fallback,
    /// and the provider's native conversation title when it becomes available.
    /// Returns whether anything changed.
    pub fn apply_hook_metadata(&mut self, id: &str, meta: &crate::hooks::HookMetadata) -> bool {
        let Ok(home) = diri_platform::home_dir()
            .map(|p| p.to_string_lossy().into_owned())
            .ok_or(std::env::VarError::NotPresent)
        else {
            return self.apply_hook_metadata_with_home(id, meta, None);
        };
        self.apply_hook_metadata_with_home(id, meta, Some(Path::new(&home)))
    }

    fn apply_hook_metadata_with_home(
        &mut self,
        id: &str,
        meta: &crate::hooks::HookMetadata,
        home: Option<&Path>,
    ) -> bool {
        self.accept_hook_metadata(id, meta, home).unwrap_or(false)
    }

    /// None means rejected, distinct from accepted metadata that did not change.
    fn accept_hook_metadata(
        &mut self,
        id: &str,
        meta: &crate::hooks::HookMetadata,
        home: Option<&Path>,
    ) -> Option<bool> {
        let stripped;
        let meta = if let Some((reason, holder)) = self.refused_conversation(id, meta) {
            diri_telemetry::event!(
                "session.conversation_refused",
                session = diri_telemetry::id(id),
                conv = meta.agent_session_id.as_deref().map(diri_telemetry::id),
                reason = reason,
                holder = holder.as_deref().map(diri_telemetry::id),
            );
            // The status signal still belongs to this PTY; only the foreign
            // identity, transcript, prompt title and workspace are dropped.
            stripped = crate::hooks::HookMetadata {
                agent_session_id: None,
                transcript_path: None,
                first_prompt_title: None,
                cwd: None,
                edited_path: None,
                ..meta.clone()
            };
            &stripped
        } else {
            meta
        };
        let mut transcript = self.records.get(id).and_then(|record| {
            if record.host.is_some() {
                return None;
            }
            let home = home?;
            let agent_id = meta
                .agent_session_id
                .as_deref()
                .or(record.agent_session_id.as_deref())?;
            let kind = record.effective_kind();
            let validate = |candidate: &str| {
                crate::history::validate_profile_transcript_path(
                    record.account_profile.as_ref(),
                    home,
                    kind,
                    agent_id,
                    &record.cwd,
                    Path::new(candidate),
                )
            };
            meta.transcript_path
                .as_deref()
                .and_then(validate)
                .or_else(|| record.transcript_path.as_deref().and_then(validate))
                .or_else(|| {
                    if kind.id() != diri_proto::AgentKind::CODEX_ID {
                        return None;
                    }
                    let profile = record.account_profile.as_ref();
                    crate::history::find_profile_codex_transcript(
                        profile,
                        home,
                        agent_id,
                        &record.cwd,
                    )
                    .or_else(|| {
                        // An unbound tab's own notify names its thread even
                        // when Codex spelled the directory differently.
                        record.agent_session_id.is_none().then(|| {
                            crate::history::find_profile_codex_transcript_any_cwd(
                                profile, home, agent_id,
                            )
                        })?
                    })
                })
        });
        // Codex children inherit the parent's Diri notify command. Their
        // thread IDs and prompts must never replace the owning conversation.
        if self.records.get(id).is_some_and(|record| {
            record.host.is_none() && record.effective_kind() == &AgentKind::CODEX
        }) && meta.agent_session_id.is_some()
        {
            let reason = match transcript.as_mut() {
                None => Some("no_transcript"),
                Some(transcript) => transcript.is_codex_subagent().then_some("subagent"),
            };
            if let Some(reason) = reason {
                diri_telemetry::event!(
                    "session.conversation_refused",
                    session = diri_telemetry::id(id),
                    conv = meta.agent_session_id.as_deref().map(diri_telemetry::id),
                    reason = reason,
                );
                return None;
            }
        }
        let native_title = self.records.get(id).and_then(|record| {
            if record.host.is_some() || !accepts_native_title(record.title_source) {
                return None;
            }
            let title = match record.kind.id() {
                diri_proto::AgentKind::CLAUDE_CODE_ID => transcript
                    .as_mut()
                    .and_then(|transcript| transcript.latest_claude_title())
                    .map(crate::history::ProviderTitle::named),
                diri_proto::AgentKind::CODEX_ID => {
                    let home = home?;
                    let agent_id = meta
                        .agent_session_id
                        .as_deref()
                        .or(record.agent_session_id.as_deref())?;
                    crate::history::profile_codex_title_details(
                        record.account_profile.as_ref(),
                        home,
                        &[agent_id],
                    )
                    .remove(agent_id)
                }
                _ => None,
            }?;
            Some(title)
        });
        let cursor = self.records.get(id).and_then(|record| {
            if !is_local_cursor_record(record) {
                return None;
            }
            crate::history::cursor_conversation(
                home?,
                &record.cwd,
                meta.agent_session_id
                    .as_deref()
                    .or(record.agent_session_id.as_deref()),
                record.created_at.0,
                &self.claimed_agent_ids(Some(id)),
            )
        });
        let record = self.records.get_mut(id)?;
        let mut changed = false;
        if let Some(agent_id) = &meta.agent_session_id
            && record.agent_session_id.as_ref() != Some(agent_id)
        {
            diri_telemetry::event!(
                "session.conversation",
                session = diri_telemetry::id(id),
                agent = diri_telemetry::id(record.kind.id()),
                conv = diri_telemetry::id(agent_id),
                previous = record.agent_session_id.as_deref().map(diri_telemetry::id),
                source = "hook",
            );
            record.agent_session_id = Some(agent_id.clone());
            record.resumability = diri_proto::Resumability::Live;
            changed = true;
        }
        if let Some(transcript) =
            transcript.map(|transcript| transcript.path().to_string_lossy().into_owned())
            && record.transcript_path.as_ref() != Some(&transcript)
        {
            diri_telemetry::debug_event!(
                "session.transcript",
                session = diri_telemetry::id(id),
                path = diri_telemetry::path_hash(&transcript),
                moved = record.transcript_path.is_some(),
            );
            record.transcript_path = Some(transcript);
            changed = true;
        }
        if let Some(conversation) = cursor {
            changed |= apply_cursor_conversation(record, conversation);
        }
        // A remote Agent's paths name the remote host's filesystem.
        if record.host.is_none() {
            changed |= crate::agent_workspace::fold(
                &mut record.agent_workspace,
                meta.cwd.as_deref(),
                meta.edited_path.as_deref(),
                DateMillis::from(std::time::SystemTime::now()),
            );
        }
        if let Some(count) = meta.background_shells {
            let shells = (count > 0).then_some(count);
            if record.background_shells != shells {
                record.background_shells = shells;
                changed = true;
            }
        }
        if repair_persisted_agent_title(record) {
            changed = true;
        }
        if let Some(title) = &meta.first_prompt_title
            && record.title_source == TitleSource::Placeholder
        {
            record.title = title.clone();
            record.title_source = TitleSource::FirstPrompt;
            changed = true;
        }
        if let Some(title) = native_title {
            changed |= apply_provider_title(record, &title);
        }
        if changed {
            record.updated_at = DateMillis::from(std::time::SystemTime::now());
        }
        let recovery_snapshot = changed.then(|| record.clone());
        if let Some(record) = recovery_snapshot.as_ref() {
            let _ = self.write_recovery_capsule(record);
        }
        Some(changed)
    }

    /// SIGSTOPs a session's whole tree and records it as hibernated. The PTY
    /// and holder stay alive; wake is one SIGCONT away.
    pub fn hibernate(
        &mut self,
        id: &str,
        reason: diri_proto::HibernationReason,
    ) -> std::io::Result<()> {
        let tree = {
            let session = self.sessions.get(id).ok_or_else(|| not_found(id))?;
            // Close the input gate before the tree stops: a write that
            // passed an open gate after SIGSTOP would wedge in the PTY.
            let _ = session.set_hibernated(true);
            match session.signal_tree(diri_platform::signals::SIGSTOP) {
                Ok(tree) => tree,
                Err(error) => {
                    let _ = session.set_hibernated(false);
                    return Err(error);
                }
            }
        };
        self.set_hibernation(
            id,
            Some(diri_proto::HibernationInfo {
                since: std::time::SystemTime::now().into(),
                reason,
                tree_pids: tree.iter().map(|(pid, _)| *pid).collect(),
                tree_start_times: Some(tree.into_iter().collect()),
            }),
        );
        Ok(())
    }

    /// Folds a governor sample into the record; returns the event to publish
    /// when anything actually changed (carrying only the changed facets, as
    /// the Swift daemon does).
    pub fn apply_resource_sample(
        &mut self,
        id: &str,
        memory_bytes: Option<u64>,
        ports: Option<Vec<diri_proto::PortInfo>>,
        artifacts: Option<Vec<diri_proto::SessionArtifact>>,
    ) -> Option<diri_proto::SessionResourcesEvent> {
        let record = self.records.get_mut(id)?;
        let mut memory_changed = false;
        let mut ports_changed = false;
        let mut artifacts_changed = false;
        if let Some(memory) = memory_bytes
            && record.memory_bytes != Some(memory)
        {
            record.memory_bytes = Some(memory);
            memory_changed = true;
        }
        if let Some(ports) = ports
            && record.listening_ports.as_deref().unwrap_or_default() != ports
        {
            record.listening_ports = Some(ports);
            ports_changed = true;
        }
        // A session's own list restarts empty when the daemon does, so a
        // sample adds to what the record already holds rather than replacing it.
        let artifacts = artifacts.map(|artifacts| {
            crate::artifacts::merge(record.artifacts.iter().flatten().cloned().chain(artifacts))
        });
        if let Some(artifacts) = artifacts
            && record.artifacts.as_deref().unwrap_or_default() != artifacts
        {
            record.artifacts = Some(artifacts);
            artifacts_changed = true;
        }
        if !(memory_changed || ports_changed || artifacts_changed) {
            return None;
        }
        Some(diri_proto::SessionResourcesEvent {
            id: record.id.clone(),
            memory_bytes: memory_changed.then_some(record.memory_bytes).flatten(),
            listening_ports: if ports_changed {
                record.listening_ports.clone()
            } else {
                None
            },
            artifacts: if artifacts_changed {
                record.artifacts.clone()
            } else {
                None
            },
        })
    }

    /// Replaces the record's PR statuses when they materially changed.
    /// Returns whether they did.
    pub fn apply_pull_request_statuses(
        &mut self,
        id: &str,
        statuses: Vec<diri_proto::PullRequestStatus>,
    ) -> bool {
        let Some(record) = self.records.get_mut(id) else {
            return false;
        };
        let current = record.pull_requests.as_deref().unwrap_or_default();
        let materially_same = current.len() == statuses.len()
            && current.iter().zip(&statuses).all(|(a, b)| {
                // fetched_at always moves; compare everything else.
                let mut b_pinned = b.clone();
                b_pinned.fetched_at = a.fetched_at;
                *a == b_pinned
            });
        if materially_same {
            return false;
        }
        record.pull_requests = (!statuses.is_empty()).then_some(statuses);
        record.updated_at = DateMillis::from(std::time::SystemTime::now());
        true
    }

    /// Applies an arbitrary record mutation (migrate's in-place rewrite).
    pub fn update_record(&mut self, id: &str, mutate: impl FnOnce(&mut SessionRecord)) {
        if let Some(record) = self.records.get_mut(id) {
            mutate(record);
            record.updated_at = DateMillis::from(std::time::SystemTime::now());
        }
    }

    pub fn set_hibernation(&mut self, id: &str, info: Option<diri_proto::HibernationInfo>) {
        if let Some(record) = self.records.get_mut(id) {
            record.hibernation = info;
            record.updated_at = DateMillis::from(std::time::SystemTime::now());
        }
    }

    /// Upserts a local project by its deterministic root-derived id.
    pub fn add_project(&mut self, root: &str) -> serde_json::Value {
        self.ensure_session_project(root, None)
    }

    /// Ensures every Session has a concrete first-level Project record. The
    /// host remains an execution property of Sessions; the project id carries
    /// the location namespace and prevents cross-host path collisions.
    pub fn ensure_session_project(&mut self, root: &str, host: Option<&str>) -> serde_json::Value {
        let id = session_project_id(root, host).0;
        if let Some(existing) = self
            .projects
            .iter_mut()
            .find(|project| project.get("id").and_then(|value| value.as_str()) == Some(&id))
        {
            // Records persisted before projects carried their host learn it
            // here; without it a remote project with no live sessions cannot
            // tell the app which machine owns its root.
            if let Some(host) = host
                && existing.get("host").is_none()
            {
                existing["host"] = serde_json::Value::String(host.to_owned());
            }
            return existing.clone();
        }
        let name = Path::new(root)
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| root.to_string());
        let mut project = serde_json::json!({ "id": id, "root": root, "name": name });
        if let Some(host) = host {
            project["host"] = serde_json::Value::String(host.to_owned());
        }
        self.projects.push(project.clone());
        project
    }

    /// Files `id` and every session it spawned under `project`, which must
    /// already be a known project on the session's own host. The project id
    /// carries the host namespace, so a match proves both. Processes keep
    /// their working directories; only the grouping (and what a restart
    /// reloads it as) changes. Returns the ids that moved.
    pub fn set_project(
        &mut self,
        id: &str,
        project: &diri_proto::ProjectId,
    ) -> Result<Vec<String>, SetProjectError> {
        let record = self
            .records
            .get(id)
            .ok_or_else(|| SetProjectError::NotFound(id.to_owned()))?;
        let root = self
            .projects
            .iter()
            .find(|candidate| {
                candidate.get("id").and_then(|value| value.as_str()) == Some(project.0.as_str())
            })
            .and_then(|candidate| candidate.get("root").and_then(|value| value.as_str()))
            .ok_or_else(|| SetProjectError::UnknownProject(project.0.clone()))?;
        if session_project_id(root, record.host.as_deref()) != *project {
            return Err(SetProjectError::OtherHost);
        }
        let mut moved = vec![id.to_owned()];
        let mut index = 0;
        while index < moved.len() {
            let parent = moved[index].clone();
            let children: Vec<String> = self
                .records
                .values()
                .filter(|child| child.parent.as_ref().is_some_and(|p| p.0 == parent))
                .map(|child| child.id.0.clone())
                .filter(|child| !moved.contains(child))
                .collect();
            moved.extend(children);
            index += 1;
        }
        let now = DateMillis::from(std::time::SystemTime::now());
        let mut changed = Vec::new();
        for moved_id in moved {
            if let Some(record) = self.records.get_mut(&moved_id)
                && record.project_id != *project
            {
                record.project_id = project.clone();
                record.updated_at = now;
                changed.push(moved_id);
            }
        }
        Ok(changed)
    }

    pub fn rename(&mut self, id: &str, title: &str) -> std::io::Result<()> {
        let record = self.records.get_mut(id).ok_or_else(|| not_found(id))?;
        record.title = title.to_string();
        record.title_source = TitleSource::UserRename;
        record.updated_at = DateMillis::from(std::time::SystemTime::now());
        Ok(())
    }

    /// The session's own Agent naming it. A name the user or Diri gave is
    /// never replaced, unless `for_user` says the user asked the Agent for
    /// this one, which then lands as an explicit name later Agent names
    /// leave alone. Returns what the session is called afterwards and
    /// whether that changed.
    pub fn name_by_agent(
        &mut self,
        id: &str,
        name: &str,
        for_user: bool,
    ) -> std::io::Result<AgentNaming> {
        let record = self.records.get_mut(id).ok_or_else(|| not_found(id))?;
        let normalized = if for_user {
            diri_proto::session_naming::normalize_user_name(name)
        } else {
            diri_proto::session_naming::normalize_agent_name(name)
        };
        let title = match normalized {
            Ok(title) => title,
            Err(invalid) => return Ok(AgentNaming::Invalid(invalid)),
        };
        if !for_user && is_explicit_title(record.title_source) {
            return Ok(AgentNaming::Explicit(record.title.clone()));
        }
        let source = if for_user {
            TitleSource::DirijorAssigned
        } else {
            TitleSource::AgentNamed
        };
        if record.title == title && record.title_source == source {
            return Ok(AgentNaming::Unchanged(title));
        }
        record.title.clone_from(&title);
        record.title_source = source;
        record.updated_at = DateMillis::from(std::time::SystemTime::now());
        Ok(AgentNaming::Named(title))
    }

    /// Moves an ended resumable record to another checkout of the same
    /// project and persists the change as one logical operation. Validation of
    /// repository membership and target ownership lives in the control method.
    ///
    /// Persistence can fail after the in-memory edit (for example, when the
    /// state directory becomes unavailable). Restore every touched field in
    /// that case so callers never observe a failed request as a hidden move
    /// that a later flush makes durable.
    pub fn reparent_worktree(
        &mut self,
        id: &str,
        cwd: String,
        branch: Option<String>,
    ) -> std::io::Result<SessionRecord> {
        let was_dirty = self.dirty;
        let previous = {
            let record = self.records.get_mut(id).ok_or_else(|| not_found(id))?;
            let previous = (
                record.cwd.clone(),
                record.worktree_path.clone(),
                record.git_branch.clone(),
                record.updated_at,
                record.terminal_cwd.take(),
                record.agent_workspace.take(),
            );
            // A terminal moved to another checkout restarts there, not in
            // the directory it had `cd`'d to in the old one.
            record.cwd.clone_from(&cwd);
            record.worktree_path = Some(cwd);
            record.git_branch = branch;
            record.updated_at = DateMillis::from(std::time::SystemTime::now());
            previous
        };

        // A confirmed move is user-visible identity metadata, not a sampled
        // field that may wait for the normal debounce. Force the atomic write
        // now so an `Ok` response means this exact checkout survived a crash.
        if let Err(error) = self.persist_now() {
            let record = self
                .records
                .get_mut(id)
                .expect("record cannot disappear during a locked mutation");
            record.cwd = previous.0;
            record.worktree_path = previous.1;
            record.git_branch = previous.2;
            record.updated_at = previous.3;
            record.terminal_cwd = previous.4;
            record.agent_workspace = previous.5;
            self.dirty = was_dirty;
            return Err(error);
        }

        Ok(self
            .records
            .get(id)
            .expect("record cannot disappear during a locked mutation")
            .clone())
    }

    pub fn mark_seen(&mut self, id: &str) -> std::io::Result<()> {
        let record = self.records.get_mut(id).ok_or_else(|| not_found(id))?;
        record.last_seen_at = Some(DateMillis::from(std::time::SystemTime::now()));
        Ok(())
    }

    /// Puts the last completed turn back behind `last_seen_at`, so the
    /// session reads "done · unseen" again until it is next viewed. Returns
    /// false when no turn has completed: there is nothing to be unread.
    pub fn mark_unread(&mut self, id: &str) -> std::io::Result<bool> {
        let record = self.records.get_mut(id).ok_or_else(|| not_found(id))?;
        let Some(completed) = record.last_turn_completed_at else {
            return Ok(false);
        };
        // One millisecond earlier keeps `last_seen_at` a real recency signal
        // for the PR monitor and the governor.
        record.last_seen_at = Some(DateMillis(completed.0 - 1.0));
        Ok(true)
    }

    /// Ends the session but keeps its record on the shelf: kill-tree,
    /// keep-record, stamp `archivedAt`.
    pub fn archive(&mut self, id: &str) -> std::io::Result<()> {
        let original = self.records.get(id).cloned().ok_or_else(|| not_found(id))?;
        self.archive_record(original)
    }

    pub(crate) fn archive_record(&mut self, original: SessionRecord) -> std::io::Result<()> {
        let id = original.id.0.clone();
        let id = id.as_str();
        let plan = LifecyclePlan::for_record(
            &original,
            LifecycleAction::Archive,
            DateMillis::from(std::time::SystemTime::now()),
        )?;
        self.state_file.verify_editable()?;
        if plan.terminate_live_session && self.sessions.contains_key(id) {
            self.terminate(id, std::time::Duration::from_millis(500))?;
        }
        // Once `terminate` ran, the stored record carries the exit; rolling
        // back to `original` would re-list a dead session as live.
        let rollback = self.records.get(id).cloned().unwrap_or(original);
        self.records.insert(
            id.to_owned(),
            plan.replacement.expect("archive keeps the record"),
        );
        if let Err(error) = self.persist_now() {
            self.records.insert(id.to_owned(), rollback);
            return Err(error);
        }
        Ok(())
    }

    pub fn unarchive(&mut self, id: &str) -> std::io::Result<()> {
        let original = self.records.get(id).cloned().ok_or_else(|| not_found(id))?;
        if original.archived_at.is_none() {
            return Ok(());
        }
        let plan = LifecyclePlan::for_record(
            &original,
            LifecycleAction::Restore,
            DateMillis::from(std::time::SystemTime::now()),
        )?;
        self.records.insert(
            id.to_owned(),
            plan.replacement.expect("restore keeps the record"),
        );
        if let Err(error) = self.persist_now() {
            self.records.insert(id.to_owned(), original);
            return Err(error);
        }
        Ok(())
    }

    /// Agent-side conversation ids already represented here, so a history
    /// scan can exclude conversations that are live sessions.
    pub fn tracked_agent_session_ids(&self) -> Vec<String> {
        self.records
            .values()
            .filter_map(|record| record.agent_session_id.clone())
            .collect()
    }

    /// The additive project list exposed through the control protocol.
    pub fn projects_raw(&self) -> &[serde_json::Value] {
        &self.projects
    }

    /// Whether an agent session other than `except` is live (terminals and
    /// notes excluded), for the `activation.second_session` milestone.
    pub fn other_live_agent(&self, except: &str) -> bool {
        self.sessions.keys().any(|id| {
            id != except
                && self
                    .records
                    .get(id)
                    .is_some_and(|record| crate::telemetry::counts_for_activation(&record.kind))
        })
    }

    pub fn live_count(&self) -> usize {
        self.sessions.len()
    }

    /// Whether `id` has a live session (running, or hibernated).
    pub fn is_live(&self, id: &str) -> bool {
        self.sessions.contains_key(id)
    }

    #[cfg(unix)]
    pub fn has_resumable_local_session(&self) -> bool {
        self.records
            .values()
            .any(|r| r.host.is_none() && !r.is_archived() && r.can_resume())
    }

    pub(crate) fn has_record(&self, id: &str) -> bool {
        self.records.contains_key(id)
    }

    pub(crate) fn knows_agent(&self, kind: &str) -> bool {
        self.engine.manifest(kind).is_some()
    }

    pub(crate) fn set_parent(&mut self, id: &str, parent: diri_proto::SessionId) {
        if let Some(record) = self.records.get_mut(id) {
            record.parent = Some(parent);
        }
    }

    /// Points a stopped local session at the conversation Diri 2 carried it
    /// on in. Whether anything changed.
    pub(crate) fn carry_on(
        &mut self,
        id: &str,
        session: &diri_proto::hand_back::HandedSession,
    ) -> bool {
        let Some(record) = self
            .records
            .get_mut(id)
            .filter(|record| record.host.is_none() && record.kind.id() == session.kind)
        else {
            return false;
        };
        let before = record.clone();
        if record.agent_session_id != session.conversation {
            record.agent_session_id = session.conversation.clone();
            record.transcript_path = None;
            record.resumability = diri_proto::Resumability::Live;
        }
        if session.named && !session.title.trim().is_empty() {
            record.title = session.title.trim().to_owned();
            record.title_source = diri_proto::TitleSource::UserRename;
        }
        record.updated_at.0 = record.updated_at.0.max(session.updated_at);
        *record != before
    }

    pub fn record_count(&self) -> usize {
        self.records.len()
    }

    /// Cheap fleet counts for the telemetry `health` gauge.
    pub fn telemetry_counts(&self) -> TelemetryCounts {
        let mut counts = TelemetryCounts {
            records: self.records.len(),
            live: self.sessions.len(),
            ..TelemetryCounts::default()
        };
        for session in self.sessions.values() {
            if session.is_held() {
                counts.held += 1;
            }
            if session.remote_stop().is_some() {
                counts.remote += 1;
            }
            if session.is_hibernated() {
                counts.hibernated += 1;
            }
            match session.status() {
                SessionStatus::Working => counts.working += 1,
                SessionStatus::NeedsInput(_) => counts.needs_input += 1,
                _ => {}
            }
        }
        counts
    }

    pub fn state_file(&self) -> &Path {
        self.state_file.path()
    }

    /// The Registry's own state-file handle, so other owners of sections in
    /// the same file share its validated image instead of re-parsing it.
    pub(crate) fn state_file_handle(&self) -> JsonStateFile {
        self.state_file.clone()
    }

    /// Session identity and owning project, without cloning or folding records.
    pub(crate) fn session_projects(&self) -> HashMap<diri_proto::SessionId, diri_proto::ProjectId> {
        self.records
            .values()
            .map(|record| (record.id.clone(), record.project_id.clone()))
            .collect()
    }

    /// Why a hook may not move `id` to the conversation it names. A tab must
    /// never flip between conversations: its title, transcript and resume
    /// target all follow `agent_session_id`.
    fn refused_conversation(
        &self,
        id: &str,
        meta: &crate::hooks::HookMetadata,
    ) -> Option<(&'static str, Option<String>)> {
        let incoming = meta.agent_session_id.as_deref()?;
        let record = self.records.get(id)?;
        let current = record.agent_session_id.as_deref();
        if current == Some(incoming) {
            return None;
        }
        if current.is_some() && !meta.binds_conversation {
            return Some(("not_session_start", None));
        }
        self.records
            .iter()
            .find(|(other, other_record)| {
                other.as_str() != id
                    && self.sessions.contains_key(other.as_str())
                    && other_record.host == record.host
                    && other_record.agent_session_id.as_deref() == Some(incoming)
            })
            .map(|(other, _)| ("held_by_other_session", Some(other.clone())))
    }

    /// Codex tabs that never learned their thread: no turn completed, or an
    /// older Engine dropped the notify. Without an id the tab cannot resume,
    /// which after a restart leaves an ended card with no way back. Codex
    /// writes its rollout at launch, so name the thread from the launch, as
    /// the account switch does. Only recent tabs: older rollouts fall outside
    /// the bounded walk anyway, and each attempt reads rollout headers.
    fn identify_unbound_codex(&mut self, home: &Path) -> Vec<String> {
        const RECENT: Duration = Duration::from_secs(8 * 24 * 60 * 60);
        let now = SystemTime::now();
        let unbound: Vec<String> = self
            .records
            .values()
            .filter(|record| record.host.is_none() && record.effective_kind() == &AgentKind::CODEX)
            .filter(|record| record.agent_session_id.as_deref().is_none_or(str::is_empty))
            .filter(|record| {
                now.duration_since(launch_time(record))
                    .is_ok_and(|age| age < RECENT)
            })
            .map(|record| record.id.0.clone())
            .collect();
        if unbound.is_empty() {
            return Vec::new();
        }
        let mut claimed = self.claimed_agent_ids(None);
        let mut identified = Vec::new();
        for id in unbound {
            let Some(record) = self.records.get_mut(&id) else {
                continue;
            };
            let codex_home = record
                .account_profile
                .as_ref()
                .map_or_else(|| home.join(".codex"), |p| PathBuf::from(&p.config_home));
            let Some((thread, path)) = crate::history::find_codex_thread_for_launch(
                &codex_home.join("sessions"),
                &record.cwd,
                launch_time(record),
                &claimed,
            ) else {
                continue;
            };
            diri_telemetry::event!(
                "session.conversation",
                session = diri_telemetry::id(&id),
                agent = diri_telemetry::id(record.kind.id()),
                conv = diri_telemetry::id(&thread),
                source = "codex_launch",
            );
            claimed.insert(thread.clone());
            record.agent_session_id = Some(thread);
            record.transcript_path = Some(path.to_string_lossy().into_owned());
            identified.push(id);
        }
        identified
    }

    fn claimed_agent_ids(&self, except: Option<&str>) -> HashSet<String> {
        self.records
            .iter()
            .filter(|(id, _)| except != Some(id.as_str()))
            .filter_map(|(_, record)| record.agent_session_id.clone())
            .collect()
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct TelemetryCounts {
    pub records: usize,
    pub live: usize,
    pub held: usize,
    pub remote: usize,
    pub hibernated: usize,
    pub working: usize,
    pub needs_input: usize,
}

/// Whether nothing has touched `record` since `boot`: every run stamps its
/// record, so an untouched one belonged to a process from an earlier boot.
fn predates_boot(record: &SessionRecord, boot: DateMillis) -> bool {
    let last_touched = [
        Some(record.created_at),
        Some(record.updated_at),
        record.last_turn_completed_at,
    ]
    .into_iter()
    .flatten()
    .map(|at| at.0)
    .fold(f64::NEG_INFINITY, f64::max);
    last_touched < boot.0
}

fn user_home() -> Option<PathBuf> {
    diri_platform::home_dir()
        .map(|p| p.into_os_string())
        .map(PathBuf::from)
}

pub(crate) fn scan_cursor_refreshes(
    requests: Vec<CursorRefreshRequest>,
) -> Vec<CursorRefreshResult> {
    let Some(home) = user_home() else {
        return Vec::new();
    };
    requests
        .into_iter()
        .map(|request| {
            let conversation = crate::history::cursor_conversation(
                &home,
                &request.cwd,
                request.agent_session_id.as_deref(),
                request.created_at.0,
                &request.claimed,
            );
            let turn = conversation
                .as_ref()
                .and_then(|conversation| conversation.transcript_path.as_deref())
                .and_then(|path| crate::history::cursor_transcript_turn(Path::new(path)));
            CursorRefreshResult {
                request,
                conversation,
                turn,
            }
        })
        .collect()
}

pub(crate) fn scan_native_title_refreshes(
    requests: Vec<NativeTitleRefreshRequest>,
    cache: &mut HashMap<PathBuf, crate::history::ClaudeTitleCacheEntry>,
) -> Vec<NativeTitleRefreshResult> {
    if requests.is_empty() {
        cache.clear();
        return Vec::new();
    }
    let Some(home) = user_home() else {
        return Vec::new();
    };
    // Group by the exact bound provider directory for this pass. Opening the
    // same SQLite database and scanning its index once per session made the
    // one-second title refresh scale with repeated filesystem/schema work.
    let mut codex_groups: HashMap<Option<&str>, Vec<&NativeTitleRefreshRequest>> = HashMap::new();
    for request in &requests {
        if request.kind.id() == AgentKind::CODEX_ID {
            codex_groups
                .entry(
                    request
                        .account_profile
                        .as_ref()
                        .map(|p| p.config_home.as_str()),
                )
                .or_default()
                .push(request);
        }
    }
    let mut codex_titles = HashMap::new();
    for group in codex_groups.values() {
        let ids: Vec<_> = group.iter().map(|r| r.agent_session_id.as_str()).collect();
        let titles = crate::history::profile_codex_title_details(
            group[0].account_profile.as_ref(),
            &home,
            &ids,
        );
        for request in group {
            if let Some(title) = titles.get(&request.agent_session_id) {
                codex_titles.insert(request.id.clone(), title.clone());
            }
        }
    }
    // Retain only the current live set. Each path is validated anew before
    // consulting the previous scan's metadata, including its provider root.
    let mut previous = std::mem::take(cache);
    requests
        .into_iter()
        .map(|request| {
            let title = match request.kind.id() {
                AgentKind::CLAUDE_CODE_ID => request
                    .transcript_path
                    .as_deref()
                    .and_then(|path| {
                        crate::history::validate_profile_transcript_path(
                            request.account_profile.as_ref(),
                            &home,
                            &request.kind,
                            &request.agent_session_id,
                            &request.cwd,
                            Path::new(path),
                        )
                    })
                    .and_then(|mut transcript| {
                        let path = transcript.path().to_owned();
                        let (title, entry) = transcript.cached_claude_title(previous.remove(&path));
                        if let Some(entry) = entry {
                            cache.insert(path, entry);
                        }
                        title
                    })
                    .map(crate::history::ProviderTitle::named),
                AgentKind::CODEX_ID => codex_titles.remove(&request.id),
                _ => None,
            };
            NativeTitleRefreshResult { request, title }
        })
        .collect()
}

fn apply_cursor_conversation(
    record: &mut SessionRecord,
    conversation: crate::history::CursorConversation,
) -> bool {
    let mut changed = false;
    if record.agent_session_id.as_deref() != Some(conversation.id.as_str()) {
        diri_telemetry::event!(
            "session.conversation",
            session = diri_telemetry::id(&record.id.0),
            agent = diri_telemetry::id(record.kind.id()),
            conv = diri_telemetry::id(&conversation.id),
            previous = record.agent_session_id.as_deref().map(diri_telemetry::id),
            source = "cursor_store",
        );
        record.agent_session_id = Some(conversation.id);
        record.resumability = diri_proto::Resumability::Live;
        changed = true;
    }
    if let Some(path) = conversation.transcript_path
        && record.transcript_path.as_ref() != Some(&path)
    {
        record.transcript_path = Some(path);
        changed = true;
    }
    let accepts_generated_title = matches!(
        record.title_source,
        TitleSource::Placeholder
            | TitleSource::FirstPrompt
            | TitleSource::TerminalTitle
            | TitleSource::Unknown
    );
    if accepts_generated_title
        && let Some(title) = conversation
            .title
            .and_then(|title| normalize_agent_title(&title))
            .filter(|title| !is_generic_terminal_title(title, &record.kind, &record.cwd))
        && (record.title != title || record.title_source != TitleSource::AgentProvided)
    {
        record.title = title;
        record.title_source = TitleSource::AgentProvided;
        changed = true;
    }
    changed
}

/// Titles a fork "Fork of …" after its source. That is Diri's placeholder,
/// not a chosen name: automatic titles keep off it, but the forked Agent may
/// name itself after its new task and the user's rename wins as always.
pub(crate) fn name_fork(record: &mut SessionRecord, source_title: &str) {
    record.title = format!("Fork of {source_title}");
    record.title_source = TitleSource::Forked;
}

/// A name someone chose on purpose: the user's own, or one Diri or a parent
/// Agent gave at spawn. Agents never replace these.
fn is_explicit_title(source: TitleSource) -> bool {
    matches!(
        source,
        TitleSource::UserRename | TitleSource::DirijorAssigned
    )
}

/// What [`Registry::name_by_agent`] did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentNaming {
    Named(String),
    Unchanged(String),
    /// Kept the user's or Diri's name, carried here.
    Explicit(String),
    Invalid(diri_proto::session_naming::InvalidName),
}

fn accepts_native_title(source: TitleSource) -> bool {
    matches!(
        source,
        TitleSource::Placeholder
            | TitleSource::FirstPrompt
            | TitleSource::TerminalTitle
            | TitleSource::AgentProvided
            | TitleSource::Unknown
    )
}

fn apply_native_title(record: &mut SessionRecord, title: &str) -> bool {
    if !accepts_native_title(record.title_source) {
        return false;
    }
    let Some(title) = normalize_agent_title(title)
        .filter(|title| !is_generic_terminal_title(title, &record.kind, &record.cwd))
    else {
        return false;
    };
    if record.title == title && record.title_source == TitleSource::AgentProvided {
        return false;
    }
    record.title = title;
    record.title_source = TitleSource::AgentProvided;
    true
}

fn apply_provider_title(
    record: &mut SessionRecord,
    candidate: &crate::history::ProviderTitle,
) -> bool {
    if candidate.source != TitleSource::FirstPrompt {
        return apply_native_title(record, &candidate.title);
    }
    let title = crate::hooks::title_from_prompt(&candidate.title);
    // Older builds promoted the database's prompt preview to AgentProvided.
    // Demote only an exact match confirmed by this identity-bound store read.
    let old_prompt = record.title_source == TitleSource::AgentProvided
        && (record.title == candidate.title || record.title == title);
    if !matches!(
        record.title_source,
        TitleSource::Placeholder | TitleSource::FirstPrompt | TitleSource::Unknown
    ) && !old_prompt
    {
        return false;
    }
    if title.is_empty()
        || (record.title == title && record.title_source == TitleSource::FirstPrompt)
    {
        return false;
    }
    record.title = title;
    record.title_source = TitleSource::FirstPrompt;
    true
}

fn is_local_cursor_record(record: &SessionRecord) -> bool {
    record.kind == diri_proto::AgentKind::CURSOR && record.host.is_none()
}

fn fold_session_view(record: &mut SessionRecord, view: &SessionView) {
    record.remote_connection = view.remote_connection;
    record.terminal_progress = view.terminal_progress;
    fold_session_status(record, view);
    if let Some(run) = record.command_run.as_mut()
        && run.ran_ms.is_none()
        && let Some(ran) = view.ran
    {
        run.ran_ms = Some(u64::try_from(ran.as_millis()).unwrap_or(u64::MAX));
    }
    // cursor-agent (and similar) stamp a brand/status OSC title as soon as
    // they are idle. That must not freeze the record as AgentProvided, or
    // the first real prompt can never name the session.
    repair_persisted_agent_title(record);
    if record.kind == diri_proto::AgentKind::SHELL {
        fold_shell_view(record, view);
        return;
    }
    if matches!(
        record.title_source,
        TitleSource::AgentProvided
            | TitleSource::AgentNamed
            | TitleSource::DirijorAssigned
            | TitleSource::Forked
            | TitleSource::UserRename
    ) {
        return;
    }
    let terminal_title = view.terminal_title.as_deref().or_else(|| {
        (view.title_source != Some(TitleSource::FirstPrompt))
            .then_some(view.title.as_deref())
            .flatten()
    });
    if let Some(title) = terminal_title.and_then(|title| normalize_terminal_title(title, record)) {
        record.title = title;
        record.title_source = TitleSource::TerminalTitle;
    } else if matches!(
        record.title_source,
        TitleSource::Placeholder | TitleSource::Unknown
    ) && view.title_source == Some(TitleSource::FirstPrompt)
        && let Some(title) = view.title.as_deref().and_then(normalize_agent_title)
    {
        // Prompt capture belongs to this Session attachment, not the durable
        // conversation. After adoption/resume its first input may be a later
        // turn. Only fill an unnamed record; otherwise this can overwrite a
        // saved/provider first prompt on every live fold and fight refreshes.
        record.title = title;
        record.title_source = TitleSource::FirstPrompt;
    }
}

/// Names a shell after what it is doing, the way a terminal's own tab would:
/// the Agent's task, the address a dev server in its foreground serves, or
/// the program there, else the directory its prompt sits in. A name the user
/// or Diri gave it is never replaced.
///
/// A remote shell reports none of this and keeps its placeholder.
fn fold_shell_view(record: &mut SessionRecord, view: &SessionView) {
    record.foreground_agent = view.foreground_agent.clone().map(AgentKind::new);
    // A recognised Agent shows its own mark, so only a plain program is kept.
    record.foreground_program = if record.foreground_agent.is_none() && !view.exited {
        view.foreground_program.clone()
    } else {
        None
    };
    if view.terminal_cwd.is_some() {
        record.terminal_cwd.clone_from(&view.terminal_cwd);
    }
    if record.host.is_none() {
        fold_foreground_ports(
            record,
            if view.exited {
                &[]
            } else {
                &view.foreground_ports
            },
        );
    }
    if matches!(
        record.title_source,
        TitleSource::AgentProvided
            | TitleSource::AgentNamed
            | TitleSource::DirijorAssigned
            | TitleSource::Forked
            | TitleSource::UserRename
    ) {
        return;
    }
    let cwd = record.terminal_cwd.as_deref().unwrap_or(&record.cwd);
    let title = record
        .foreground_agent
        .as_ref()
        .and_then(|agent| {
            let title = view.terminal_title.as_deref()?;
            normalize_terminal_title_for(title, agent, cwd)
        })
        .or_else(|| serving_title(record.foreground_ports.as_deref().unwrap_or_default()))
        // An Agent known only by name is called that, not by its executable
        // (`codebuddy-code`, `muse-bin-1.4.2`); a manifest's keeps the program.
        .or_else(|| {
            let agent = record.foreground_agent.as_ref()?;
            diri_proto::agent_names::recognized_agent_name(agent.id()).map(str::to_owned)
        })
        .or_else(|| view.foreground_program.clone())
        .or_else(|| record.terminal_cwd.as_deref().map(directory_title));
    if let Some(title) = title
        && (record.title != title || record.title_source != TitleSource::TerminalTitle)
    {
        record.title = title;
        record.title_source = TitleSource::TerminalTitle;
    }
}

/// Keeps `listening_ports` current for what a shell's foreground job serves.
/// The governor's own scan runs every couple of minutes and only while a
/// client is attached; the job's ports join the list as they open and leave
/// it with the job, so the preview link is never late or stale.
fn fold_foreground_ports(record: &mut SessionRecord, ports: &[diri_proto::PortInfo]) {
    let previous = record.foreground_ports.take().unwrap_or_default();
    record.foreground_ports = (!ports.is_empty()).then(|| ports.to_vec());
    if previous.as_slice() == ports {
        return;
    }
    let mut listening = record.listening_ports.take().unwrap_or_default();
    listening.retain(|known| !previous.iter().any(|old| old.port == known.port));
    for port in ports {
        if !listening.iter().any(|known| known.port == port.port) {
            listening.push(port.clone());
        }
    }
    listening.sort_by_key(|port| port.port);
    record.listening_ports = Some(listening);
}

/// Ports from here up are the kernel's to hand out: a worker's or a
/// debugger's, not a page anyone opens, so they never name a tab.
const EPHEMERAL_PORTS: i64 = 32768;

/// What a tab calls a dev server: the address it serves, `localhost:3000`.
/// A job serving more than one names its lowest and counts the rest,
/// `localhost:3000 +1`, since the tab has room for one address and the
/// links menu lists them all.
fn serving_title(ports: &[diri_proto::PortInfo]) -> Option<String> {
    let mut served = ports
        .iter()
        .map(|info| info.port)
        .filter(|port| (1..EPHEMERAL_PORTS).contains(port));
    let first = served.next()?;
    Some(match served.count() {
        0 => format!("localhost:{first}"),
        more => format!("localhost:{first} +{more}"),
    })
}

/// A directory as a tab names it: its last component, or `~` for home.
fn directory_title(path: &str) -> String {
    let path = path.trim_end_matches('/');
    if std::env::var_os("HOME")
        .is_some_and(|home| home.to_string_lossy().trim_end_matches('/') == path)
    {
        return "~".to_owned();
    }
    match path.rsplit('/').next() {
        Some(name) if !name.is_empty() => name.to_owned(),
        _ => "/".to_owned(),
    }
}

fn launch_time(record: &SessionRecord) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(record.created_at.0.max(0.0) as u64)
}

fn repair_codex_conversation(record: &mut SessionRecord, home: &Path) -> bool {
    if record.host.is_some() || record.effective_kind() != &AgentKind::CODEX {
        return false;
    }
    let Some(agent_id) = record.agent_session_id.as_deref() else {
        return false;
    };
    let Some((root_id, transcript)) = crate::history::codex_root_conversation(
        record.account_profile.as_ref(),
        home,
        agent_id,
        &record.cwd,
        record.transcript_path.as_deref(),
    ) else {
        return false;
    };
    if record.agent_session_id.as_deref() != Some(root_id.as_str()) {
        diri_telemetry::event!(
            "session.conversation",
            session = diri_telemetry::id(&record.id.0),
            agent = diri_telemetry::id(record.kind.id()),
            conv = diri_telemetry::id(&root_id),
            previous = record.agent_session_id.as_deref().map(diri_telemetry::id),
            source = "codex_repair",
        );
    }
    record.agent_session_id = Some(root_id);
    record.transcript_path = Some(transcript.path().to_string_lossy().into_owned());
    true
}

/// Removes terminal-brand decorations accidentally persisted as conversation
/// titles by older builds. User and Diri-assigned names are intentionally
/// untouched; only titles attributed to the Agent/PTY are safe to repair.
fn repair_persisted_agent_title(record: &mut SessionRecord) -> bool {
    // A shell's title names its foreground program, which may be `claude`.
    if record.kind == AgentKind::SHELL {
        return false;
    }
    // Once Codex has an identified native name, its literal text belongs to
    // the conversation. A valid `/rename Ready` must not be parsed as activity.
    if record.kind == AgentKind::CODEX
        && record.title_source == TitleSource::AgentProvided
        && record.agent_session_id.is_some()
    {
        return false;
    }
    if !matches!(
        record.title_source,
        TitleSource::AgentProvided | TitleSource::TerminalTitle
    ) {
        return false;
    }
    match normalize_terminal_title(&record.title, record) {
        Some(title) if title != record.title => {
            record.title = title;
            if record.kind == AgentKind::CODEX {
                record.title_source = TitleSource::TerminalTitle;
            }
            true
        }
        Some(_)
            if record.kind == AgentKind::CODEX
                && record.agent_session_id.is_none()
                && record.title_source == TitleSource::AgentProvided =>
        {
            record.title_source = TitleSource::TerminalTitle;
            true
        }
        Some(_) => false,
        None => {
            record.title = record.kind.id().to_owned();
            record.title_source = TitleSource::Placeholder;
            true
        }
    }
}

fn fold_session_status(record: &mut SessionRecord, view: &SessionView) {
    record.attention_state.clone_from(&view.attention_state);
    record.status.clone_from(&view.status);
    // Keep evidence only when it explains this exact canonical state. This is
    // both a mixed-version guard and protection against observing the reducer
    // and shared record on opposite sides of an in-flight transition.
    record.status_evidence = view
        .status_evidence
        .as_ref()
        .filter(|evidence| evidence.status == view.status)
        .cloned();
    if matches!(view.status, SessionStatus::Exited(_)) {
        // No process is left to answer a prompt.
        record.needs_input = None;
    } else {
        record.needs_input.clone_from(&view.needs_input);
    }
    if view.last_turn_completed_at > record.last_turn_completed_at {
        record.last_turn_completed_at = view.last_turn_completed_at;
    }
}

/// Resolves status-dependent facts at the one seam shared by snapshots and
/// incremental events, so clients never have to reconstruct Agent behavior.
fn fold_record_lifecycle(engine: &ManifestEngine, record: &mut SessionRecord) {
    // A local terminal that did not close itself restarts: `session.resume`
    // gives it a fresh login shell in the directory it had `cd`'d to. A
    // clean `exit` stays final, which is what lets its tab close.
    if let SessionStatus::Exited(exit) = &record.status
        && record.kind == AgentKind::SHELL
        && record.host.is_none()
    {
        let closed_itself = exit.reason == diri_proto::ExitReason::Exited && exit.code == Some(0);
        record.resumability = if closed_itself {
            diri_proto::Resumability::NotResumable
        } else {
            diri_proto::Resumability::Resumable
        };
    } else if matches!(record.status, SessionStatus::Exited(_))
        && record.resumability == diri_proto::Resumability::Live
    {
        // `Live` only records that the agent named its conversation while it
        // was running. After exit, Resume needs the stronger answer: whether
        // that conversation can actually be re-entered through its manifest.
        record.resumability = if can_reenter(engine, record) {
            diri_proto::Resumability::Resumable
        } else {
            diri_proto::Resumability::NotResumable
        };
    }
    record.capabilities = Some(engine.session_capabilities(record));
}

fn can_reenter(engine: &ManifestEngine, record: &SessionRecord) -> bool {
    engine
        .manifest(record.kind.id())
        .and_then(|manifest| manifest.agent.as_ref())
        .is_some_and(|agent| {
            agent.supports_resume()
                && (record.agent_session_id.is_some() || agent.supports_id_free_resume())
        })
}

/// The part of an Agent's OSC title that can contribute to its record name.
pub(crate) fn agent_title_line(title: &str) -> Option<&str> {
    let line = title.lines().map(str::trim).find(|line| !line.is_empty())?;
    Some(line.trim_start_matches(|character: char| {
        character.is_whitespace() || (!character.is_alphanumeric() && character != '_')
    }))
}

fn normalize_agent_title(title: &str) -> Option<String> {
    let line = agent_title_line(title)?;
    let normalized = line
        .chars()
        .filter(|character| !character.is_control())
        .take(160)
        .collect::<String>();
    let normalized = normalized.trim();
    (!normalized.is_empty()).then(|| normalized.to_owned())
}

/// OSC is a presentation surface: Codex combines activity, a thread name and
/// the project, and temporarily replaces the name while generation is pending.
/// Only a useful conversation component may become a provisional sidebar name.
fn normalize_terminal_title(title: &str, record: &SessionRecord) -> Option<String> {
    normalize_terminal_title_for(title, &record.kind, &record.cwd)
}

fn normalize_terminal_title_for(title: &str, kind: &AgentKind, cwd: &str) -> Option<String> {
    let mut title = normalize_agent_title(title)?;
    if *kind == AgentKind::CODEX {
        if let Some((name, directory)) = title.rsplit_once(" | ")
            && (directory == cwd.trim_end_matches('/').rsplit('/').next().unwrap_or("")
                || directory == cwd)
        {
            title = name.trim().to_owned();
        }
        let mut parts = Vec::new();
        for part in title.split(" | ") {
            let part = part
                .trim_matches(|c: char| c.is_whitespace() || matches!(c, '\u{2800}'..='\u{28ff}'));
            let compact = compact_alnum(&part.to_ascii_lowercase());
            if matches!(
                compact.as_str(),
                "renaming"
                    | "naming"
                    | "untitled"
                    | "newchat"
                    | "actionrequired"
                    | "working"
                    | "thinking"
                    | "idle"
                    | "ready"
                    | "done"
            ) {
                return None;
            }
            if part.is_empty() {
                continue;
            }
            parts.push(part);
        }
        title = parts.join(" | ");
    }
    (!title.is_empty() && !is_generic_terminal_title(&title, kind, cwd)).then_some(title)
}

fn is_generic_terminal_title(title: &str, kind: &AgentKind, cwd: &str) -> bool {
    let title = title.trim().to_ascii_lowercase();
    let compact_title = title
        .chars()
        .filter(|character| character.is_alphanumeric())
        .collect::<String>();
    let cwd = cwd.trim_end_matches('/').to_ascii_lowercase();
    let directory = cwd.rsplit('/').next().unwrap_or(&cwd);
    title == cwd
        || title == directory
        || matches!(
            compact_title.as_str(),
            "claude"
                | "claudecode"
                | "codex"
                | "cursor"
                | "cursoragent"
                | "gemini"
                | "terminal"
                | "shell"
        )
        || (*kind == diri_proto::AgentKind::CURSOR && is_cursor_status_title(&title))
}

fn is_cursor_status_title(title: &str) -> bool {
    let rest = title
        .strip_prefix("cursor agent")
        .or_else(|| title.strip_prefix("cursor-agent"));
    if let Some(rest) = rest {
        let compact: String = rest
            .chars()
            .filter(|character| character.is_alphanumeric())
            .collect();
        if compact.is_empty() || is_cursor_status_stamp(&compact) {
            return true;
        }
    }
    title
        .rsplit_once(" - ")
        .is_some_and(|(_, stamp)| is_cursor_status_stamp(&compact_alnum(stamp)))
}

fn compact_alnum(value: &str) -> String {
    value
        .chars()
        .filter(|character| character.is_alphanumeric())
        .collect()
}

fn is_cursor_status_stamp(compact: &str) -> bool {
    compact.starts_with("working")
        || matches!(
            compact,
            "ready"
                | "thinking"
                | "generating"
                | "idle"
                | "newchat"
                | "planning"
                | "queued"
                | "runningshellcommand"
                | "loadingconversation"
                | "reconnecting"
                | "movingtocloud"
                | "reviewingchanges"
                | "waitingforyou"
                | "waitingforconfirmation"
        )
}

fn recovered_record(capsule: diri_proto::recovery::SessionRecoveryCapsule) -> SessionRecord {
    let now = DateMillis::from(std::time::SystemTime::now());
    let project_id = session_project_id(&capsule.cwd, None);
    SessionRecord {
        command_run: None,
        attention_state: None,
        id: capsule.session_id,
        kind: AgentKind::new(capsule.manifest_id),
        cwd: capsule.cwd,
        project_id,
        worktree_path: None,
        git_branch: None,
        title: "Recovered session".into(),
        title_source: TitleSource::Placeholder,
        account_profile: capsule.account_profile,
        originating_prompt: None,
        agent_session_id: capsule.agent_session_id,
        transcript_path: capsule.transcript_path,
        status: SessionStatus::Starting,
        status_evidence: None,
        needs_input: None,
        resumability: Resumability::Live,
        capabilities: None,
        parent: None,
        created_at: capsule.created_at,
        updated_at: now,
        last_turn_completed_at: None,
        last_seen_at: None,
        pinned: false,
        archived_at: None,
        host: None,
        remote_persistence: None,
        remote_connection: None,
        hibernation: None,
        memory_bytes: None,
        artifacts: None,
        pull_requests: None,
        listening_ports: None,
        foreground_agent: None,
        foreground_program: None,
        terminal_cwd: None,
        agent_workspace: None,
        note_id: None,
        foreground_ports: None,
        terminal_progress: None,
        background_shells: None,
        scheduled_run: None,
    }
}

/// Directory beside the state file holding immutable completed terminals.
pub const COMPLETED_TERMINALS_DIR_NAME: &str = "completed-terminals";

/// One exited run ready to be retained. Publish after releasing the Registry.
pub struct CompletedPublication {
    directory: PathBuf,
    record: SessionRecord,
    key: crate::completed_terminal::CompletedRunKey,
    capture: crate::session::CompletedCapture,
}

impl CompletedPublication {
    pub fn session_id(&self) -> &str {
        &self.record.id.0
    }

    /// Creates the owner-only directory on first use, then publishes exactly
    /// this run. A second publication of the same run is refused by the store.
    pub fn publish(self) -> Result<(), crate::completed_terminal::StorageError> {
        ensure_private_dir(&self.directory)?;
        let store = crate::completed_terminal::CompletedTerminalStore::open(&self.directory)?;
        store.publish(
            &self.record,
            &self.key,
            &self.capture.checkpoint,
            &self.capture.exit,
        )
    }
}

/// The set of artifacts retention must keep, captured under the Registry.
pub struct CompletedRetention {
    directory: PathBuf,
    keep: std::collections::HashSet<String>,
}

impl CompletedRetention {
    pub fn keeps(&self, name: &str) -> bool {
        self.keep.contains(name)
    }

    /// Removes orphans and evicts beyond the store's bounds. A directory that
    /// was never created has nothing to retain.
    pub fn apply(
        self,
    ) -> Result<crate::completed_terminal::RetentionReport, crate::completed_terminal::StorageError>
    {
        let store = match crate::completed_terminal::CompletedTerminalStore::open(&self.directory) {
            Ok(store) => store,
            Err(crate::completed_terminal::StorageError::Io(error))
                if error.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(Default::default());
            }
            Err(error) => return Err(error),
        };
        store.retain(&self.keep)
    }
}

/// A completed record's retained run, captured under the Registry lock.
pub struct CompletedRunHandle {
    directory: PathBuf,
    record: SessionRecord,
    key: crate::completed_terminal::CompletedRunKey,
}

impl CompletedRunHandle {
    pub fn record(&self) -> &SessionRecord {
        &self.record
    }

    pub fn key(&self) -> &crate::completed_terminal::CompletedRunKey {
        &self.key
    }

    /// Loads outside the Registry. `None` means this exact run was never
    /// retained; the caller must then revalidate the record it captured.
    pub fn load(
        &self,
    ) -> Result<
        Option<crate::completed_terminal::CompletedTerminal>,
        crate::completed_terminal::StorageError,
    > {
        let store = match crate::completed_terminal::CompletedTerminalStore::open(&self.directory) {
            Ok(store) => store,
            Err(crate::completed_terminal::StorageError::Io(error))
                if error.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        store.load(&self.record, &self.key)
    }
}

fn ensure_private_dir(directory: &Path) -> std::io::Result<()> {
    diri_platform::security::private_dir_all(directory)
}

/// Why [`Registry::set_project`] refused.
#[derive(Debug, PartialEq, Eq)]
pub enum SetProjectError {
    NotFound(String),
    UnknownProject(String),
    OtherHost,
}

fn not_found(id: &str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::NotFound, format!("no session {id}"))
}

/// The checkout a remote worktree Session belongs under, when an older
/// Engine filed the worktree itself as the Session's project. Remote
/// worktrees are created as `{checkout}-{branch slug}` (see
/// `git::CREATE_WORKTREE_SCRIPT`), so the checkout is recoverable without
/// reaching the host.
fn remote_worktree_checkout(record: &SessionRecord, project_root: &str) -> Option<String> {
    record.host.as_ref()?;
    if record.worktree_path.as_deref() != Some(project_root) {
        return None;
    }
    let slug = crate::git::branch_to_path_slug(record.git_branch.as_deref()?);
    let checkout = project_root.strip_suffix(&format!("-{slug}"))?;
    (!slug.is_empty() && checkout.starts_with('/') && checkout.len() > 1)
        .then(|| checkout.to_owned())
}

/// Stable FNV-1a-shaped hash over a project location, truncated to 48 bits.
/// The historical multiplier is intentionally retained so existing local
/// project ids remain stable.
fn project_id(root: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in root.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_1000_0000_01B3);
    }
    format!("p_{:012x}", hash & 0xFFFF_FFFF_FFFF)
}

/// Stable project identity for the directory and machine that own a Session.
/// Local IDs remain compatible with `project.add`; remote IDs are namespaced
/// by host id so identical paths on different machines never share a node.
pub(crate) fn session_project_id(root: &str, host: Option<&str>) -> diri_proto::ProjectId {
    let location = host.map_or_else(|| root.to_owned(), |host| format!("ssh\0{host}\0{root}"));
    diri_proto::ProjectId(project_id(&location))
}

#[cfg(test)]
mod tests {
    use super::*;
    use diri_proto::{
        AgentKind, DateMillis, ExitReason, ProjectId, Resumability, SessionId, TitleSource,
    };

    #[test]
    fn title_refresh_batch_keeps_profiles_with_the_same_thread_id_separate() {
        let root = tempfile::tempdir().unwrap();
        let mut requests = Vec::new();
        for label in ["Personal", "Work"] {
            let config = root.path().join(label);
            std::fs::create_dir_all(&config).unwrap();
            let db = rusqlite::Connection::open(config.join("state_1.sqlite")).unwrap();
            db.execute_batch("CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT);")
                .unwrap();
            db.execute("INSERT INTO threads VALUES ('same-thread', ?1)", [label])
                .unwrap();
            for index in 0..2 {
                requests.push(NativeTitleRefreshRequest {
                    account_profile: Some(diri_proto::AgentAccountProfile {
                        id: label.into(),
                        label: label.into(),
                        agent: "codex".into(),
                        host: None,
                        config_home: config.to_string_lossy().into_owned(),
                        is_default: false,
                        login_store: None,
                    }),
                    id: format!("{label}-{index}"),
                    kind: AgentKind::CODEX,
                    cwd: "/tmp".into(),
                    agent_session_id: "same-thread".into(),
                    transcript_path: None,
                });
            }
        }
        let refreshed = scan_native_title_refreshes(requests, &mut HashMap::new());
        assert_eq!(refreshed.len(), 4);
        for result in refreshed {
            assert_eq!(
                result.title.as_ref().map(|title| title.title.as_str()),
                Some(
                    result
                        .request
                        .account_profile
                        .as_ref()
                        .unwrap()
                        .label
                        .as_str()
                )
            );
        }
    }

    fn record(id: &str) -> SessionRecord {
        SessionRecord {
            command_run: None,
            attention_state: None,
            id: SessionId(id.into()),
            kind: AgentKind::SHELL,
            cwd: "/tmp".into(),
            project_id: ProjectId("p".into()),
            worktree_path: None,
            git_branch: None,
            title: "test".into(),
            title_source: TitleSource::Placeholder,
            account_profile: None,
            originating_prompt: None,
            agent_session_id: None,
            transcript_path: None,
            status: SessionStatus::Starting,
            status_evidence: None,
            needs_input: None,
            resumability: Resumability::NotResumable,
            capabilities: None,
            parent: None,
            created_at: DateMillis(0.0),
            updated_at: DateMillis(0.0),
            last_turn_completed_at: None,
            last_seen_at: None,
            pinned: false,
            archived_at: None,
            host: None,
            remote_persistence: None,
            remote_connection: None,
            hibernation: None,
            memory_bytes: None,
            artifacts: None,
            pull_requests: None,
            listening_ports: None,
            foreground_agent: None,
            foreground_program: None,
            terminal_cwd: None,
            agent_workspace: None,
            note_id: None,
            foreground_ports: None,
            terminal_progress: None,
            background_shells: None,
            scheduled_run: None,
        }
    }

    fn engine() -> Arc<ManifestEngine> {
        let dir = crate::detect::bundled_manifest_dir()
            .canonicalize()
            .expect("manifests");
        let (engine, _) = ManifestEngine::load_dir(&dir).expect("load");
        Arc::new(engine)
    }

    #[test]
    fn a_resource_sweep_is_not_handed_records_that_own_no_processes() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        for index in 0..200 {
            let mut archived = record(&format!("archived-{index}"));
            archived.archived_at = Some(DateMillis(1.0));
            registry.records.insert(archived.id.0.clone(), archived);
        }
        let mut frozen = record("frozen");
        frozen.hibernation = Some(diri_proto::HibernationInfo {
            since: DateMillis(1.0),
            reason: diri_proto::HibernationReason::Idle,
            tree_pids: vec![1234],
            tree_start_times: None,
        });
        registry.records.insert("frozen".into(), frozen);

        assert_eq!(
            registry.records().len(),
            201,
            "what the sweep used to clone"
        );
        let governed = registry.governed_records();
        assert_eq!(governed.len(), 1, "what it clones now");
        assert_eq!(governed[0].id.0, "frozen");
    }

    fn hibernated(id: &str) -> SessionRecord {
        let mut frozen = record(id);
        frozen.hibernation = Some(diri_proto::HibernationInfo {
            since: DateMillis(1.0),
            reason: diri_proto::HibernationReason::Idle,
            tree_pids: vec![1234],
            tree_start_times: None,
        });
        frozen.memory_bytes = Some(1 << 20);
        frozen.listening_ports = Some(Vec::new());
        frozen.status = SessionStatus::NeedsInput(diri_proto::NeedsInputKind::Permission);
        frozen
    }

    #[test]
    fn an_archived_hibernated_record_drops_its_live_facts() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        registry
            .records
            .insert("frozen".into(), hibernated("frozen"));
        registry.archive("frozen").unwrap();
        let archived = registry.record("frozen").unwrap();
        assert!(matches!(archived.status, SessionStatus::Exited(_)));
        assert_eq!(archived.hibernation, None);
        assert_eq!(archived.memory_bytes, None);
        assert_eq!(archived.listening_ports, None);
        assert_eq!(archived.needs_input, None);
        assert!(
            registry.governed_records().is_empty(),
            "the governor must not sample a dead tree's pids"
        );
    }

    #[test]
    fn a_reopened_record_does_not_claim_its_old_hibernation() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut frozen = hibernated("frozen");
        frozen.cwd = temp.path().to_string_lossy().into_owned();
        registry.records.insert("frozen".into(), frozen);
        registry.remove("frozen", temp.path()).unwrap();
        let reopened = registry.reopen_last_closed().unwrap();
        assert!(matches!(reopened.status, SessionStatus::Exited(_)));
        assert_eq!(reopened.hibernation, None);
        assert!(registry.governed_records().is_empty());
    }

    #[test]
    fn a_restarted_session_adds_links_instead_of_forgetting_old_ones() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        registry.records.insert("s".into(), record("s"));
        let link = |url: &str, at: f64| diri_proto::SessionArtifact {
            kind: diri_proto::ArtifactKind::Link,
            url: url.into(),
            first_seen_at: DateMillis(at),
        };
        registry.apply_resource_sample("s", None, None, Some(vec![link("https://a.dev/x", 1.0)]));
        // After a daemon restart the session's own list starts over.
        let event = registry
            .apply_resource_sample("s", None, None, Some(vec![link("https://b.dev/y", 2.0)]))
            .expect("the new link is an update");
        let urls: Vec<_> = event
            .artifacts
            .unwrap()
            .into_iter()
            .map(|artifact| artifact.url)
            .collect();
        assert_eq!(urls, ["https://a.dev/x", "https://b.dev/y"]);
        assert!(
            registry
                .apply_resource_sample("s", None, None, Some(vec![link("https://a.dev/x", 3.0)]))
                .is_none(),
            "a link the record already holds changes nothing"
        );
    }

    #[test]
    fn launch_reservation_rejects_overlapping_owners_and_wrong_record_state() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        assert!(registry.reserve_launch("s_1", false).is_err());
        registry.reserve_launch("s_1", true).unwrap();
        assert!(registry.reserve_launch("s_1", true).is_err());
        registry.release_launch("s_1");
        registry.records.insert("s_1".into(), record("s_1"));
        assert!(registry.reserve_launch("s_1", true).is_err());
        registry.reserve_launch("s_1", false).unwrap();
        assert!(registry.reserve_launch("s_1", false).is_err());
        registry.release_launch("s_1");
        registry.reserve_launch("s_1", false).unwrap();
    }

    #[test]
    fn restart_does_not_restore_a_persisted_connected_transport_claim() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), &path);
        let mut session = record("remote");
        session.host = Some("fixture".into());
        session.remote_connection = Some(diri_proto::RemoteConnection {
            state: diri_proto::RemoteConnectionState::Connected,
            since: DateMillis(123.0),
        });
        registry.insert_record(session);
        registry.persist().unwrap();
        let mut restarted = Registry::new(engine(), path);
        restarted.load().unwrap();
        assert_eq!(restarted.records()[0].remote_connection, None);
    }

    #[cfg(unix)]
    fn file_identity(path: &Path) -> (u64, i64, i64) {
        use std::os::unix::fs::MetadataExt;
        let metadata = std::fs::metadata(path).unwrap();
        (metadata.ino(), metadata.mtime(), metadata.mtime_nsec())
    }

    #[cfg(unix)]
    #[test]
    fn an_unchanged_persist_does_not_rewrite_the_state_file() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), &path);
        registry.insert_record(record("s_1"));
        registry.persist_now().unwrap();
        let written = file_identity(&path);

        registry.persist_now().unwrap();
        registry.persist_for_shutdown().unwrap();
        assert_eq!(file_identity(&path), written);

        registry.mark_seen("s_1").unwrap();
        registry.persist_now().unwrap();
        assert_ne!(file_identity(&path), written);
        let state: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert!(state["sessions"][0]["lastSeenAt"].is_number());
    }

    #[test]
    fn registry_persist_keeps_sections_other_writers_own() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), &path);
        registry.insert_record(record("s_1"));
        registry.persist_now().unwrap();

        // A separate handle, as another process would have, writes its own
        // section after the Registry cached the file.
        let workspaces = crate::workspace::WorkspaceStore::new(&path);
        let created = workspaces
            .apply(
                diri_proto::workspace::WorkspaceMutationParams {
                    expected_revision: 0,
                    mutation: diri_proto::workspace::WorkspaceMutation::CreateWorkspace {
                        name: "kept".into(),
                    },
                },
                &HashSet::new(),
            )
            .unwrap();
        let mut document: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        document["future"] = serde_json::json!({"theme": "plum"});
        std::fs::write(&path, serde_json::to_vec(&document).unwrap()).unwrap();

        registry.mark_seen("s_1").unwrap();
        registry.persist_now().unwrap();

        let state: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert!(state["sessions"][0]["lastSeenAt"].is_number());
        assert_eq!(state["future"]["theme"], "plum");
        assert_eq!(
            crate::workspace::WorkspaceStore::new(&path)
                .snapshot()
                .unwrap(),
            created
        );
    }

    #[test]
    fn a_background_flush_never_lands_an_older_snapshot_over_a_newer_one() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), &path);
        registry.insert_record(record("older"));
        registry.persist_deferred();
        // The flusher serializes under the lock, then commits after release...
        let batch = registry.take_dirty_batch().expect("dirty batch");
        // ...while a request thread persists newer state synchronously first.
        registry.insert_record(record("newer"));
        registry.persist_now().unwrap();
        batch.commit().unwrap();

        let mut reloaded = Registry::new(engine(), &path);
        assert_eq!(reloaded.load().unwrap(), 2);
        assert!(reloaded.record("newer").is_some());
    }

    #[test]
    fn state_round_trips_through_the_swift_file_shape() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");

        let mut registry = Registry::new(engine(), &state_file);
        registry.records.insert("s_1".into(), record("s_1"));
        registry.persist().expect("persist");

        // The shape on disk is what the Swift daemon expects.
        let raw: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read")).expect("parse");
        assert_eq!(raw["version"], 1);
        assert!(raw["sessions"].is_array());
        assert!(raw["projects"].is_array());
        assert_eq!(raw["sessions"][0]["id"], "s_1");

        let mut reloaded = Registry::new(engine(), &state_file);
        assert_eq!(reloaded.load().expect("load"), 1);
        assert_eq!(reloaded.records()[0].id.0, "s_1");
    }

    #[test]
    fn shutdown_persistence_commits_a_snapshot_deferred_by_the_debounce() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), &state_file);

        registry.insert_record(record("before"));
        registry.persist().expect("initial persist");
        registry.insert_record(record("latest"));
        registry.persist().expect("debounced persist");

        let deferred: PersistedState =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read deferred state"))
                .expect("parse deferred state");
        assert_eq!(
            deferred.sessions.len(),
            1,
            "the second regular persist should still be waiting for the flusher"
        );

        registry
            .persist_for_shutdown()
            .expect("shutdown persistence");
        let committed: PersistedState =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read committed state"))
                .expect("parse committed state");
        assert_eq!(
            committed
                .sessions
                .iter()
                .map(|record| record.id.0.as_str())
                .collect::<Vec<_>>(),
            ["before", "latest"]
        );
    }

    #[test]
    fn failed_worktree_persistence_rolls_back_every_metadata_field() {
        let temp = tempfile::tempdir().expect("temp");
        let blocked_parent = temp.path().join("not-a-directory");
        std::fs::write(&blocked_parent, b"file").expect("blocking file");
        let mut registry = Registry::new(engine(), blocked_parent.join("state.json"));
        let mut original = record("s_move");
        original.cwd = "/repo/main".into();
        original.worktree_path = Some("/repo/main".into());
        original.git_branch = Some("main".into());
        original.updated_at = DateMillis(42.0);
        original.terminal_cwd = Some("/repo/main/src".into());
        registry.records.insert("s_move".into(), original.clone());

        let error = registry
            .reparent_worktree("s_move", "/repo/feature".into(), Some("feature".into()))
            .expect_err("unwritable state path must fail");
        assert!(
            matches!(
                error.kind(),
                std::io::ErrorKind::AlreadyExists | std::io::ErrorKind::NotADirectory
            ),
            "unexpected error: {error}"
        );

        let current = registry.records.get("s_move").expect("record");
        assert_eq!(current.cwd, original.cwd);
        assert_eq!(current.worktree_path, original.worktree_path);
        assert_eq!(current.git_branch, original.git_branch);
        assert_eq!(current.updated_at, original.updated_at);
        assert_eq!(current.terminal_cwd, original.terminal_cwd);
        assert!(!registry.dirty, "failed edit must not be flushed later");
    }

    /// Spawns a live, long-running session whose record claims `Working`.
    #[cfg(unix)]
    fn spawn_live(registry: &mut Registry, id: &str, root: &Path) {
        let mut live = record(id);
        live.status = SessionStatus::Working;
        live.cwd = root.to_string_lossy().into_owned();
        registry
            .spawn(
                SessionSpec {
                    id: id.into(),
                    pty: crate::pty::PtySpec::new(
                        vec!["/bin/sh".into(), "-c".into(), "sleep 30".into()],
                        root,
                    ),
                    manifest_id: AgentKind::SHELL_ID.into(),
                    authority: crate::status::Authority::ProcessOnly,
                    logs_dir: root.join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                live,
            )
            .expect("spawn");
        assert!(registry.sessions.contains_key(id));
    }

    #[cfg(unix)]
    #[test]
    fn failed_persist_after_terminate_rolls_back_to_the_exited_record() {
        let temp = tempfile::tempdir().expect("temp");
        let root = temp.path().canonicalize().expect("root");
        let mut registry = Registry::new(engine(), root.join("state.json"));

        spawn_live(&mut registry, "removed", &root);
        registry.fail_next_persist = true;
        registry
            .remove("removed", &root.join("logs"))
            .expect_err("injected persist failure");
        assert!(
            !registry.sessions.contains_key("removed"),
            "tree was killed"
        );
        let restored = registry.records.get("removed").expect("rolled back");
        assert!(
            matches!(restored.status, SessionStatus::Exited(_)),
            "remove rollback re-listed a dead session as {:?}",
            restored.status
        );
        assert!(registry.recently_closed.is_empty());

        spawn_live(&mut registry, "archived", &root);
        registry.fail_next_persist = true;
        registry
            .archive("archived")
            .expect_err("injected persist failure");
        assert!(
            !registry.sessions.contains_key("archived"),
            "tree was killed"
        );
        let restored = registry.records.get("archived").expect("rolled back");
        assert!(
            matches!(restored.status, SessionStatus::Exited(_)),
            "archive rollback re-listed a dead session as {:?}",
            restored.status
        );
        assert_eq!(restored.archived_at, None, "the archive itself was undone");
    }

    #[test]
    fn destructive_lifecycle_edits_stop_before_unwritable_state() {
        let temp = tempfile::tempdir().expect("temp");
        let blocked_parent = temp.path().join("not-a-directory");
        std::fs::write(&blocked_parent, b"file").expect("blocking file");
        let mut registry = Registry::new(engine(), blocked_parent.join("state.json"));
        let original = record("guarded");
        registry.insert_record(original.clone());

        registry
            .archive("guarded")
            .expect_err("archive must not outrun persistence");
        assert_eq!(registry.records.get("guarded"), Some(&original));

        registry
            .remove("guarded", temp.path())
            .expect_err("remove must not outrun persistence");
        assert_eq!(registry.records.get("guarded"), Some(&original));
        assert!(registry.recently_closed.is_empty());
    }

    #[test]
    fn loading_repairs_same_path_sessions_into_host_scoped_projects() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let mut forge = record("forge");
        forge.cwd = "/srv/app".into();
        forge.host = Some("forge".into());
        let mut build = record("build");
        build.cwd = "/srv/app".into();
        build.host = Some("build".into());
        let state = PersistedState::current(vec![forge, build], Vec::new());
        std::fs::write(&state_file, serde_json::to_vec(&state).expect("encode")).expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        let records = registry.records();
        assert_ne!(records[0].project_id, records[1].project_id);
        assert_eq!(registry.projects_raw().len(), 2);
    }

    /// The project record — not its sessions — is what tells the app which
    /// machine owns a root: after the last session of a remote project is
    /// closed, launch surfaces must still spawn on that host, not locally
    /// with the remote path as cwd. Pre-host records learn theirs on ensure.
    #[test]
    fn projects_record_their_owning_host_and_legacy_records_learn_it() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let local = registry.ensure_session_project("/workspace/app", None);
        assert_eq!(local.get("host"), None);
        let remote = registry.ensure_session_project("/srv/app", Some("forge"));
        assert_eq!(remote["host"], "forge");

        // A record persisted before projects carried hosts: same id, no host.
        let id = session_project_id("/srv/legacy", Some("forge")).0;
        registry
            .projects
            .push(serde_json::json!({ "id": id, "root": "/srv/legacy", "name": "legacy" }));
        let repaired = registry.ensure_session_project("/srv/legacy", Some("forge"));
        assert_eq!(repaired["host"], "forge");
    }

    /// Older records stored `projectID` as the raw directory path instead of a
    /// hashed id. Load recomputes identity, so those are repaired in place
    /// rather than left as a second, path-shaped namespace — and records that
    /// already carry a hashed id keep it, so an existing sidebar does not
    /// fragment into duplicate project rows.
    #[test]
    fn loading_repairs_path_shaped_project_ids_and_leaves_hashed_ones_alone() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let root = "/workspace/app";

        let mut legacy = record("legacy");
        legacy.cwd = root.into();
        legacy.project_id = ProjectId(root.to_owned());
        let mut hashed = record("hashed");
        hashed.cwd = root.into();
        hashed.project_id = session_project_id(root, None);
        let expected = hashed.project_id.clone();

        let state = PersistedState::current(vec![legacy, hashed], Vec::new());
        std::fs::write(&state_file, serde_json::to_vec(&state).expect("encode")).expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        let records = registry.records();
        assert!(
            records.iter().all(|record| record.project_id == expected),
            "both records should share one repaired project identity: {:?}",
            records
                .iter()
                .map(|record| &record.project_id)
                .collect::<Vec<_>>()
        );
        assert_eq!(
            registry.projects_raw().len(),
            1,
            "the repair must not leave a second project row behind"
        );
    }

    #[test]
    fn loading_files_remote_worktrees_under_their_checkout() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let mut sessions = Vec::new();
        let mut projects = Vec::new();
        for (id, branch) in [("a", "slop/invite-flow"), ("b", "slop/trash-popover")] {
            let path = format!(
                "/home/me/code/anara-{}",
                crate::git::branch_to_path_slug(branch)
            );
            let mut session = record(id);
            session.host = Some("forge".into());
            session.cwd = path.clone();
            session.worktree_path = Some(path.clone());
            session.git_branch = Some(branch.into());
            session.project_id = session_project_id(&path, Some("forge"));
            projects.push(serde_json::json!({
                "id": session.project_id.0,
                "root": path,
                "name": "worktree",
                "host": "forge",
            }));
            sessions.push(session);
        }
        // A plain remote session in a directory that merely ends in a dash
        // keeps its own project.
        let mut plain = record("plain");
        plain.host = Some("forge".into());
        plain.cwd = "/home/me/code/tool-main".into();
        plain.git_branch = Some("main".into());
        plain.project_id = session_project_id(&plain.cwd, Some("forge"));
        projects.push(serde_json::json!({
            "id": plain.project_id.0,
            "root": plain.cwd,
            "name": "tool-main",
            "host": "forge",
        }));
        sessions.push(plain);
        let state = PersistedState::current(sessions, projects);
        std::fs::write(&state_file, serde_json::to_vec(&state).expect("encode")).expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        let checkout = session_project_id("/home/me/code/anara", Some("forge"));
        let mut records = registry.records();
        records.sort_by(|a, b| a.id.0.cmp(&b.id.0));
        assert_eq!(records[0].project_id, checkout);
        assert_eq!(records[1].project_id, checkout);
        assert_eq!(
            records[2].project_id,
            session_project_id("/home/me/code/tool-main", Some("forge"))
        );
        let mut roots = registry
            .projects_raw()
            .iter()
            .map(|project| project["root"].as_str().unwrap().to_owned())
            .collect::<Vec<_>>();
        roots.sort();
        assert_eq!(roots, ["/home/me/code/anara", "/home/me/code/tool-main"]);

        let mut reloaded = Registry::new(engine(), &state_file);
        reloaded.load().expect("reload");
        assert_eq!(reloaded.projects_raw().len(), 2, "the repair is persisted");
    }

    #[test]
    fn loading_keeps_a_linked_worktree_under_its_project_root() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let project_root = "/workspace/app";
        let project_id = session_project_id(project_root, None);
        let mut worktree = record("worktree");
        worktree.cwd = "/workspace/app-feature".into();
        worktree.worktree_path = Some(worktree.cwd.clone());
        worktree.project_id = project_id.clone();
        let state = PersistedState::current(
            vec![worktree],
            vec![serde_json::json!({
                "id": project_id.0,
                "root": project_root,
                "name": "app"
            })],
        );
        std::fs::write(&state_file, serde_json::to_vec(&state).expect("encode")).expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        let loaded = registry.records().pop().expect("record");
        assert_eq!(loaded.project_id, session_project_id(project_root, None));
        assert_eq!(registry.projects_raw().len(), 1);
    }

    /// An exited record whose agent had named its conversation is the case
    /// every Resume affordance gates on, and each of them checks for
    /// `Resumable` — a record left on `Live` reads to all of them as "cannot
    /// be resumed" and the button is never drawn.
    #[test]
    fn a_conversation_that_outlived_its_session_reports_resumable() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let mut dead = record("s_dead");
        dead.kind = AgentKind::CLAUDE_CODE;
        dead.agent_session_id = Some("conv-1".into());
        dead.resumability = Resumability::Live;
        dead.status = SessionStatus::Exited(diri_proto::ExitInfo {
            reason: diri_proto::ExitReason::Exited,
            code: Some(255),
            signal: None,
            system_restart: false,
            interrupted: false,
        });
        registry.records.insert("s_dead".into(), dead);

        assert_eq!(
            registry.record("s_dead").expect("record").resumability,
            Resumability::Resumable
        );
    }

    /// The machine-death case. Holders die with the Mac, so the records they
    /// were reporting for come back saying `Working` with nobody behind them.
    /// Left alone they read as running to every consumer: the app dials a
    /// socket that will never answer and spins "Reconnecting terminal…"
    /// forever, and no Resume is offered because the session still looks live.
    #[test]
    fn a_local_session_whose_holder_died_with_the_machine_is_reaped_into_resumable() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let mut orphan = record("s_orphan");
        orphan.kind = AgentKind::CLAUDE_CODE;
        orphan.agent_session_id = Some("conv-1".into());
        orphan.resumability = Resumability::Live;
        orphan.status = SessionStatus::Working;
        registry.records.insert("s_orphan".into(), orphan);

        // No holder sockets: exactly what an empty holders dir looks like
        // after the machine that owned them went down.
        let holders_dir = temp.path().join("holders");
        std::fs::create_dir_all(&holders_dir).expect("holders dir");
        let holder = HolderConfig {
            holders_dir,
            executable: temp.path().join("diri-holder"),
        };
        assert!(registry.restore(&holder, temp.path()).is_empty());

        let reaped = registry.record("s_orphan").expect("record");
        assert!(matches!(reaped.status, SessionStatus::Exited(_)));
        assert_eq!(reaped.resumability, Resumability::Resumable);
    }

    /// Remote sessions live in authenticated Holders on another machine: they
    /// outlive this daemon and this Mac, so the reap pass must not touch them.
    /// Marking one exited would strand still-running work behind a Resume
    /// button that starts a second agent on top of the first.
    #[test]
    fn a_remote_session_survives_the_reap() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let mut remote = record("s_remote");
        remote.kind = AgentKind::CLAUDE_CODE;
        remote.host = Some("forge".into());
        remote.status = SessionStatus::Working;
        registry.records.insert("s_remote".into(), remote);

        let holders_dir = temp.path().join("holders");
        std::fs::create_dir_all(&holders_dir).expect("holders dir");
        let holder = HolderConfig {
            holders_dir,
            executable: temp.path().join("diri-holder"),
        };
        registry.restore(&holder, temp.path());

        assert_eq!(
            registry.record("s_remote").expect("record").status,
            SessionStatus::Working
        );
    }

    /// Without a conversation id there is nothing to re-enter, and offering
    /// Resume would only produce an agent that fails to launch.
    #[test]
    fn an_exited_session_with_no_conversation_id_is_not_resumable() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let mut dead = record("s_dead");
        dead.kind = AgentKind::CLAUDE_CODE;
        dead.resumability = Resumability::Live;
        dead.status = SessionStatus::Exited(diri_proto::ExitInfo {
            reason: diri_proto::ExitReason::Exited,
            code: Some(0),
            signal: None,
            system_restart: false,
            interrupted: false,
        });
        registry.records.insert("s_dead".into(), dead);

        assert_eq!(
            registry.record("s_dead").expect("record").resumability,
            Resumability::NotResumable
        );
    }

    /// A running session keeps saying `Live`: resumability only becomes a
    /// question once the agent is gone.
    #[test]
    fn a_running_session_keeps_reporting_live() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));

        let mut running = record("s_live");
        running.kind = AgentKind::CLAUDE_CODE;
        running.agent_session_id = Some("conv-1".into());
        running.resumability = Resumability::Live;
        running.status = SessionStatus::Idle;
        registry.records.insert("s_live".into(), running);

        assert_eq!(
            registry.record("s_live").expect("record").resumability,
            Resumability::Live
        );
    }

    /// Interop against the state file the Swift daemon actually maintains.
    ///
    /// Ignored by default because it needs a real one. Point
    /// `DIRI_INTEROP_STATE` at a **copy** — never at the live file, which the
    /// running daemon rewrites:
    ///
    /// ```sh
    /// cp "~/Library/Application Support/Dirijor/state.json" /tmp/state.json
    /// DIRI_INTEROP_STATE=/tmp/state.json cargo test -p diri-engine -- --ignored
    /// ```
    #[test]
    #[ignore = "needs DIRI_INTEROP_STATE pointing at a copy of a Swift-written state.json"]
    fn reads_the_state_file_the_swift_daemon_wrote() {
        let Ok(raw) = std::env::var("DIRI_INTEROP_STATE") else {
            eprintln!("skipped: DIRI_INTEROP_STATE is not set");
            return;
        };
        let path = PathBuf::from(raw);
        let original: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("parse");
        let session_count = original["sessions"].as_array().map_or(0, Vec::len);
        let project_count = original["projects"].as_array().map_or(0, Vec::len);
        assert!(session_count > 0, "pick a state file with sessions in it");

        let temp = tempfile::tempdir().expect("temp");
        let working = temp.path().join("state.json");
        std::fs::copy(&path, &working).expect("copy");

        let mut registry = Registry::new(engine(), &working);
        assert_eq!(
            registry.load().expect("the real state file must parse"),
            session_count,
            "every session record should survive the round trip"
        );

        // Writing it back must not lose anything the Swift daemon owns.
        registry.persist().expect("persist");
        let rewritten: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&working).expect("read")).expect("parse");
        assert_eq!(rewritten["version"], 1);
        assert_eq!(
            rewritten["projects"].as_array().map_or(0, Vec::len),
            project_count,
            "projects this engine does not model must be carried through"
        );
        assert_eq!(
            rewritten["sessions"].as_array().map_or(0, Vec::len),
            session_count
        );
    }

    #[test]
    fn a_missing_state_file_is_a_fresh_start_not_an_error() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("absent.json"));
        assert_eq!(registry.load().expect("load"), 0);
    }

    #[test]
    fn an_unparseable_state_file_is_quarantined_rather_than_overwritten() {
        // Treating a corrupt file as a fresh install would erase every session
        // record on the next write.
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        std::fs::write(&state_file, b"{ not json").expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        let error = registry.load().expect_err("corrupt state must be an error");
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);

        assert!(
            temp.path().join("state.json.corrupt").exists(),
            "the unreadable file should still be recoverable by hand"
        );
    }

    #[test]
    fn a_record_from_a_newer_build_never_takes_the_fleet_down() {
        // 2026-09-15: an older daemon met one titleSource value it did not
        // know and quarantined all 86 sessions. One unreadable record must
        // cost nothing: the rest load, and it is written back untouched for
        // the build that can read it.
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let readable = serde_json::to_value(record("s_readable")).expect("encode");
        let mut future = serde_json::to_value(record("s_future")).expect("encode");
        future["titleSource"] = serde_json::json!("fromTheFuture");
        future["newField"] = serde_json::json!({ "kept": true });
        std::fs::write(
            &state_file,
            serde_json::to_vec(&serde_json::json!({
                "version": 1,
                "projects": [],
                "sessions": [readable, future.clone()],
            }))
            .expect("encode state"),
        )
        .expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        assert_eq!(
            registry.load().expect("one bad record is not a bad file"),
            1
        );
        assert!(registry.record("s_readable").is_some());
        assert!(!temp.path().join("state.json.corrupt").exists());
        assert!(
            registry.referenced_session_ids().contains("s_future"),
            "the orphan sweep must not delete an unreadable session's files"
        );

        registry.insert_record(record("s_new"));
        registry.persist_now().expect("persist");
        let written: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read")).expect("json");
        let sessions = written["sessions"].as_array().expect("sessions");
        assert_eq!(sessions.len(), 3);
        assert!(
            sessions.contains(&future),
            "the unreadable record must survive the write verbatim"
        );
    }

    #[test]
    fn unknown_record_fields_survive_a_downgrade_round_trip() {
        // A nightly writes fields this (stable) build does not know, at the
        // top level and inside `accountProfile`. Loading and persisting the
        // record, even after editing it, must not drop them.
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let profile = diri_proto::AgentAccountProfile {
            id: "work".into(),
            label: "Work".into(),
            agent: "claude-code".into(),
            host: None,
            config_home: "/home/me/.claude-work".into(),
            is_default: false,
            login_store: None,
        };
        let mut original = record("s_newer");
        original.account_profile = Some(profile.clone());
        let mut raw = serde_json::to_value(&original).expect("encode");
        raw["futureTopLevel"] = serde_json::json!({ "kept": true });
        raw["accountProfile"]["futureScope"] = serde_json::json!("org:acme");
        std::fs::write(
            &state_file,
            serde_json::to_vec(&serde_json::json!({
                "version": 1,
                "projects": [],
                "sessions": [raw],
            }))
            .expect("encode state"),
        )
        .expect("write");
        let read_back = |path: &Path| -> serde_json::Value {
            let state: serde_json::Value =
                serde_json::from_slice(&std::fs::read(path).expect("read")).expect("json");
            state["sessions"][0].clone()
        };

        let mut registry = Registry::new(engine(), &state_file);
        assert_eq!(registry.load().expect("load"), 1);
        let mut edited = registry.record("s_newer").expect("record");
        edited.title = "renamed".into();
        registry.insert_record(edited.clone());
        registry.persist_now().expect("persist");
        let written = read_back(&state_file);
        assert_eq!(written["title"], "renamed", "this build's edit is written");
        assert_eq!(
            written["futureTopLevel"],
            serde_json::json!({ "kept": true })
        );
        assert_eq!(written["accountProfile"]["futureScope"], "org:acme");
        assert_eq!(written["accountProfile"]["id"], "work");

        // A second build generation (load what we wrote) keeps them too.
        drop(registry);
        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("reload");
        registry.persist_now().expect("persist again");
        let written = read_back(&state_file);
        assert_eq!(
            written["futureTopLevel"],
            serde_json::json!({ "kept": true })
        );
        assert_eq!(written["accountProfile"]["futureScope"], "org:acme");

        // Switching the account replaces the profile: the old profile's
        // unknown field must not attach to the new one.
        edited.account_profile = Some(diri_proto::AgentAccountProfile {
            id: "personal".into(),
            config_home: "/home/me/.claude".into(),
            ..profile
        });
        registry.insert_record(edited);
        registry.persist_now().expect("persist switch");
        let written = read_back(&state_file);
        assert_eq!(written["accountProfile"]["id"], "personal");
        assert!(written["accountProfile"].get("futureScope").is_none());
        assert_eq!(
            written["futureTopLevel"],
            serde_json::json!({ "kept": true })
        );
    }

    #[test]
    fn a_state_file_from_a_newer_format_is_served_read_only() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        let body = serde_json::to_vec(&serde_json::json!({
            "version": PersistedState::VERSION + 1,
            "projects": [],
            "sessions": [serde_json::to_value(record("s_kept")).expect("encode")],
        }))
        .expect("encode state");
        std::fs::write(&state_file, &body).expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        assert_eq!(registry.load().expect("a newer file still loads"), 1);
        assert!(registry.record("s_kept").is_some());
        registry.insert_record(record("s_new"));
        let error = registry.persist_now().expect_err("must refuse to write");
        assert_eq!(error.kind(), std::io::ErrorKind::Unsupported);
        registry.persist_deferred();
        assert!(registry.take_dirty_batch().is_none());
        drop(registry);
        assert_eq!(
            std::fs::read(&state_file).expect("read"),
            body,
            "the newer file must be left byte for byte"
        );
    }

    #[test]
    fn quarantines_never_replace_an_earlier_one() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        for body in [&b"{ first"[..], &b"{ second"[..]] {
            std::fs::write(&state_file, body).expect("write");
            let mut registry = Registry::new(engine(), &state_file);
            registry.load().expect_err("corrupt state must be an error");
        }
        let mut kept: Vec<Vec<u8>> = std::fs::read_dir(temp.path())
            .expect("dir")
            .filter_map(Result::ok)
            .filter(|entry| entry.file_name().to_string_lossy().contains(".corrupt"))
            .map(|entry| std::fs::read(entry.path()).expect("read"))
            .collect();
        kept.sort();
        assert_eq!(kept, vec![b"{ first".to_vec(), b"{ second".to_vec()]);
    }

    #[test]
    fn unknown_projects_survive_a_write() {
        // Additive fields outside the minimal Project model are not discarded.
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        std::fs::write(
            &state_file,
            br#"{"version":1,"projects":[{"id":"p1","name":"keep me"}],"sessions":[]}"#,
        )
        .expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        registry.persist().expect("persist");

        let raw: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read")).expect("parse");
        assert_eq!(raw["projects"][0]["name"], "keep me");
    }

    #[test]
    fn unknown_top_level_state_survives_a_registry_write() {
        let temp = tempfile::tempdir().expect("temp");
        let state_file = temp.path().join("state.json");
        std::fs::write(
            &state_file,
            br#"{"version":1,"projects":[],"sessions":[],"future":{"theme":"plum"}}"#,
        )
        .expect("write");

        let mut registry = Registry::new(engine(), &state_file);
        registry.load().expect("load");
        registry.insert_record(record("new"));
        registry.persist().expect("persist");

        let raw: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).expect("read")).expect("parse");
        assert_eq!(raw["future"], serde_json::json!({"theme": "plum"}));
        assert_eq!(raw["sessions"][0]["id"], "new");
    }

    #[test]
    fn project_identity_includes_the_execution_host() {
        let local = session_project_id("/workspace/app", None);
        let forge = session_project_id("/workspace/app", Some("forge"));
        let build = session_project_id("/workspace/app", Some("build"));
        assert_ne!(local, forge);
        assert_ne!(forge, build);
        assert_eq!(forge, session_project_id("/workspace/app", Some("forge")));
    }

    #[test]
    fn live_claude_metadata_promotes_the_generated_conversation_title() {
        let temp = tempfile::tempdir().expect("temp");
        let agent_id = "0199f2c4-1a2b-4c3d-8e9f-000000000009";
        let transcript = temp
            .path()
            .join(".claude/projects/-tmp")
            .join(format!("{agent_id}.jsonl"));
        std::fs::create_dir_all(transcript.parent().expect("parent")).expect("mkdir");
        std::fs::write(
            &transcript,
            "{\"type\":\"user\",\"message\":{\"content\":\"vague prompt\"}}\n\
             {\"type\":\"ai-title\",\"aiTitle\":\"Repair remote session recovery\"}\n",
        )
        .expect("write transcript");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        session.agent_session_id = Some(agent_id.to_owned());
        session.title = "vague prompt".to_owned();
        session.title_source = TitleSource::FirstPrompt;
        registry.insert_record(session);

        assert!(registry.apply_hook_metadata_with_home(
            "claude",
            &crate::hooks::HookMetadata {
                transcript_path: Some(transcript.to_string_lossy().into_owned()),
                ..crate::hooks::HookMetadata::default()
            },
            Some(temp.path()),
        ));

        let updated = registry.record("claude").expect("record");
        assert_eq!(updated.title, "Repair remote session recovery");
        assert_eq!(updated.title_source, TitleSource::AgentProvided);
    }

    #[test]
    fn claude_background_shells_fold_into_the_record_until_none_run() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        registry.insert_record(session);
        let report = |shells| crate::hooks::HookMetadata {
            background_shells: shells,
            ..crate::hooks::HookMetadata::default()
        };
        let shells =
            |registry: &Registry| registry.record("claude").expect("record").background_shells;

        assert!(registry.apply_hook_metadata_with_home("claude", &report(Some(2)), None));
        assert_eq!(shells(&registry), Some(2));
        // A payload without a task list is no news.
        assert!(!registry.apply_hook_metadata_with_home("claude", &report(None), None));
        assert_eq!(shells(&registry), Some(2));
        assert!(registry.apply_hook_metadata_with_home("claude", &report(Some(0)), None));
        assert_eq!(shells(&registry), None);
    }

    fn claude_transcript(home: &Path, agent_id: &str, title: &str) -> String {
        let transcript = home
            .join(".claude/projects/-tmp")
            .join(format!("{agent_id}.jsonl"));
        std::fs::create_dir_all(transcript.parent().expect("parent")).expect("mkdir");
        std::fs::write(
            &transcript,
            format!("{{\"type\":\"ai-title\",\"aiTitle\":\"{title}\"}}\n"),
        )
        .expect("write transcript");
        transcript.to_string_lossy().into_owned()
    }

    fn claude_hook(event: &str, agent_id: &str, transcript: &str) -> crate::hooks::HookMetadata {
        crate::hooks::parse_claude_hook(
            event,
            &serde_json::json!({
                "session_id": agent_id,
                "transcript_path": transcript,
                "prompt": "unrelated prompt",
            }),
            std::time::SystemTime::now(),
        )
        .expect("parsed")
        .1
    }

    /// Two Claude conversations reporting through one tab's environment made
    /// the tab flip between them on every hook, swapping its title with the
    /// other tab's.
    #[test]
    fn only_session_start_moves_a_claude_tab_to_another_conversation() {
        let temp = tempfile::tempdir().expect("temp");
        let vanta = "0199f2c4-1a2b-4c3d-8e9f-0000000000a1";
        let perf = "0199f2c4-1a2b-4c3d-8e9f-0000000000b2";
        let vanta_path = claude_transcript(temp.path(), vanta, "Vanta audit");
        let perf_path = claude_transcript(temp.path(), perf, "Performance pass");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        session.agent_session_id = Some(vanta.to_owned());
        session.transcript_path = Some(vanta_path.clone());
        registry.insert_record(session);
        let home = Some(temp.path());

        assert!(registry.apply_hook_metadata_with_home(
            "claude",
            &claude_hook("Stop", vanta, &vanta_path),
            home,
        ));
        assert_eq!(registry.record("claude").unwrap().title, "Vanta audit");

        for event in ["UserPromptSubmit", "Stop", "SubagentStop", "PreToolUse"] {
            registry.apply_hook_metadata_with_home(
                "claude",
                &claude_hook(event, perf, &perf_path),
                home,
            );
            let record = registry.record("claude").unwrap();
            assert_eq!(record.agent_session_id.as_deref(), Some(vanta), "{event}");
            assert_eq!(record.transcript_path.as_deref(), Some(&*vanta_path));
            assert_eq!(record.title, "Vanta audit", "{event}");
        }

        // `/resume` and `/clear` announce the switch with SessionStart.
        assert!(registry.apply_hook_metadata_with_home(
            "claude",
            &claude_hook("SessionStart", perf, &perf_path),
            home,
        ));
        let record = registry.record("claude").unwrap();
        assert_eq!(record.agent_session_id.as_deref(), Some(perf));
        assert_eq!(record.transcript_path.as_deref(), Some(&*perf_path));
        assert_eq!(record.title, "Performance pass");
    }

    #[cfg(unix)]
    #[test]
    fn a_tab_never_takes_a_conversation_another_live_tab_holds() {
        let temp = tempfile::tempdir().expect("temp");
        let mine = "0199f2c4-1a2b-4c3d-8e9f-0000000000c3";
        let theirs = "0199f2c4-1a2b-4c3d-8e9f-0000000000d4";
        let mine_path = claude_transcript(temp.path(), mine, "Mine");
        let theirs_path = claude_transcript(temp.path(), theirs, "Theirs");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        for (id, agent_id, path) in [("a", mine, &mine_path), ("b", theirs, &theirs_path)] {
            let mut session = record(id);
            session.kind = AgentKind::CLAUDE_CODE;
            session.agent_session_id = Some(agent_id.to_owned());
            session.transcript_path = Some(path.clone());
            session.title = if id == "a" { "Mine" } else { "Theirs" }.into();
            session.title_source = TitleSource::AgentProvided;
            registry
                .spawn(
                    SessionSpec {
                        id: id.into(),
                        pty: crate::PtySpec::new(vec!["/bin/cat".into()], "/tmp"),
                        manifest_id: "claude-code".into(),
                        authority: crate::Authority::ProcessOnly,
                        logs_dir: temp.path().join("logs"),
                        holder: None,
                        remote: None,
                        defer_launch: false,
                    },
                    session,
                )
                .unwrap();
        }

        registry.apply_hook_metadata_with_home(
            "a",
            &claude_hook("SessionStart", theirs, &theirs_path),
            Some(temp.path()),
        );
        let a = registry.record("a").unwrap();
        assert_eq!(a.agent_session_id.as_deref(), Some(mine));
        assert_eq!(a.title, "Mine");
        assert_eq!(
            registry.record("b").unwrap().agent_session_id.as_deref(),
            Some(theirs)
        );
    }

    #[cfg(unix)]
    #[test]
    fn codex_subagent_notify_does_not_replace_the_parent_conversation() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join(".codex/sessions/2026/09/15");
        std::fs::create_dir_all(&root).unwrap();
        let parent = root.join("rollout-now-parent.jsonl");
        std::fs::write(
            &parent,
            serde_json::json!({
                "type": "session_meta", "payload": {
                    "id": "parent", "cwd": "/tmp", "source": "cli"
                }
            })
            .to_string(),
        )
        .unwrap();
        std::fs::write(root.join("rollout-now-child.jsonl"), serde_json::json!({
            "type": "session_meta", "payload": {
                "id": "child", "cwd": "/tmp", "parent_thread_id": "parent",
                "source": {"subagent": {"thread_spawn": {"parent_thread_id": "parent", "depth": 1}}}
            }
        }).to_string()).unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        session.agent_session_id = Some("parent".into());
        session.transcript_path = Some(parent.to_string_lossy().into_owned());
        registry.insert_record(session);
        let (_, metadata) = crate::hooks::parse_codex_notify(&serde_json::json!({
            "type": "agent-turn-complete", "thread-id": "child",
            "input-messages": ["child task"]
        }))
        .unwrap();
        registry.apply_hook_metadata_with_home("codex", &metadata, Some(temp.path()));
        let updated = registry.record("codex").unwrap();
        assert_eq!(updated.agent_session_id.as_deref(), Some("parent"));
        assert_eq!(updated.transcript_path.as_deref(), parent.to_str());
        assert_ne!(updated.title, "child task");

        // A child can finish before the parent's first notify establishes its
        // identity. Transcript evidence must reject that callback as well.
        let mut unbound = updated.clone();
        unbound.agent_session_id = None;
        unbound.transcript_path = None;
        registry.insert_record(unbound);
        assert_eq!(
            registry.accept_hook_metadata("codex", &metadata, Some(temp.path())),
            None
        );
        assert!(registry.record("codex").unwrap().agent_session_id.is_none());

        // An older Engine may already have persisted the child identity.
        let mut damaged = updated;
        damaged.agent_session_id = Some("child".into());
        damaged.transcript_path = Some(
            root.join("rollout-now-child.jsonl")
                .to_string_lossy()
                .into_owned(),
        );
        registry.insert_record(damaged);
        registry.persist_now().unwrap();
        let mut reloaded = Registry::new(engine(), temp.path().join("state.json"));
        reloaded.load_with_home(Some(temp.path())).unwrap();
        let mut damaged = reloaded.record("codex").unwrap();
        assert_eq!(damaged.agent_session_id.as_deref(), Some("parent"));
        assert_eq!(damaged.transcript_path.as_deref(), parent.to_str());
        assert!(!repair_codex_conversation(&mut damaged, temp.path()));
        let disk: serde_json::Value =
            serde_json::from_slice(&std::fs::read(temp.path().join("state.json")).unwrap())
                .unwrap();
        assert_eq!(disk["sessions"][0]["agentSessionID"], "parent");
        assert_eq!(
            reloaded
                .recovery_store("codex")
                .read_capsule()
                .unwrap()
                .unwrap()
                .agent_session_id
                .as_deref(),
            Some("parent")
        );

        // A missing/unreadable rollout cannot prove that a new ID is a root.
        let missing = crate::hooks::HookMetadata {
            agent_session_id: Some("unverified-child".into()),
            ..Default::default()
        };
        assert!(!reloaded.apply_hook_metadata_with_home("codex", &missing, Some(temp.path())));
        assert_eq!(
            reloaded
                .record("codex")
                .unwrap()
                .agent_session_id
                .as_deref(),
            Some("parent")
        );
    }

    #[cfg(unix)]
    #[test]
    fn codex_notify_keeps_its_thread_when_codex_spells_the_cwd_differently() {
        let temp = tempfile::tempdir().expect("temp");
        let real = temp.path().join("projects/app");
        std::fs::create_dir_all(&real).expect("mkdir");
        let link = temp.path().join("code");
        std::os::unix::fs::symlink(temp.path().join("projects"), &link).expect("symlink");
        let sessions = temp.path().join(".codex/sessions/2026/10/07");
        std::fs::create_dir_all(&sessions).expect("mkdir");
        let rollout = |id: &str, cwd: &Path| {
            let path = sessions.join(format!("rollout-now-{id}.jsonl"));
            std::fs::write(
                &path,
                serde_json::json!({
                    "type": "session_meta", "payload": {"id": id, "cwd": cwd}
                })
                .to_string()
                    + "\n",
            )
            .expect("write rollout");
            path
        };
        // Codex records getcwd(): the resolved directory, not the symlink.
        let resolved = rollout("thread-a", &real.canonicalize().unwrap());
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        session.cwd = link.join("app").to_string_lossy().into_owned();
        registry.insert_record(session.clone());
        let notify = |thread: &str| crate::hooks::HookMetadata {
            agent_session_id: Some(thread.to_owned()),
            binds_conversation: true,
            ..crate::hooks::HookMetadata::default()
        };
        assert!(registry.apply_hook_metadata_with_home(
            "codex",
            &notify("thread-a"),
            Some(temp.path())
        ));
        let bound = registry.record("codex").expect("record");
        assert_eq!(bound.agent_session_id.as_deref(), Some("thread-a"));
        assert_eq!(bound.transcript_path.as_deref(), resolved.to_str());

        // An unbound tab trusts its own notify even when the directories
        // share no spelling at all (the subagent guard still applies).
        let elsewhere = rollout("thread-b", Path::new("/somewhere/else"));
        registry.insert_record(session);
        assert!(registry.apply_hook_metadata_with_home(
            "codex",
            &notify("thread-b"),
            Some(temp.path())
        ));
        let bound = registry.record("codex").expect("record");
        assert_eq!(bound.agent_session_id.as_deref(), Some("thread-b"));
        assert_eq!(bound.transcript_path.as_deref(), elsewhere.to_str());

        // Once bound, a thread from another directory never re-points it.
        rollout("thread-c", Path::new("/somewhere/else"));
        assert_eq!(
            registry.accept_hook_metadata("codex", &notify("thread-c"), Some(temp.path())),
            None
        );
        assert_eq!(
            registry
                .record("codex")
                .unwrap()
                .agent_session_id
                .as_deref(),
            Some("thread-b")
        );
    }

    #[test]
    fn unbound_codex_tabs_learn_their_thread_from_the_launch_on_load() {
        let temp = tempfile::tempdir().expect("temp");
        let launched = SystemTime::now() - Duration::from_secs(60);
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        session.created_at = DateMillis::from(launched);
        session.status = SessionStatus::Exited(ExitInfo::restart(true));
        registry.insert_record(session);
        let mut stale = record("old");
        stale.kind = AgentKind::CODEX;
        stale.created_at = DateMillis::from(launched - Duration::from_secs(30 * 24 * 60 * 60));
        registry.insert_record(stale);
        registry.persist_now().unwrap();

        let sessions = temp.path().join(
            [".codex", "sessions", "2026", "10", "07"]
                .iter()
                .collect::<std::path::PathBuf>(),
        );
        std::fs::create_dir_all(&sessions).expect("mkdir");
        let rollout = sessions.join("rollout-now-thread-l.jsonl");
        std::fs::write(
            &rollout,
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"thread-l\",\"cwd\":\"/tmp\"}}\n",
        )
        .expect("write rollout");

        let mut reloaded = Registry::new(engine(), temp.path().join("state.json"));
        reloaded.load_with_home(Some(temp.path())).unwrap();
        let bound = reloaded.record("codex").expect("record");
        assert_eq!(bound.agent_session_id.as_deref(), Some("thread-l"));
        assert_eq!(bound.transcript_path.as_deref(), rollout.to_str());
        // One thread names one tab; the month-old tab is left alone.
        assert!(reloaded.record("old").unwrap().agent_session_id.is_none());
        let disk: serde_json::Value =
            serde_json::from_slice(&std::fs::read(temp.path().join("state.json")).unwrap())
                .unwrap();
        let ids: Vec<_> = disk["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|s| s["agentSessionID"].as_str())
            .collect();
        assert_eq!(ids, ["thread-l"]);
    }

    #[test]
    fn first_codex_notify_associates_the_matching_live_rollout() {
        let temp = tempfile::tempdir().expect("temp");
        let transcript = temp.path().join(
            [
                ".codex",
                "sessions",
                "2026",
                "08",
                "13",
                "rollout-now-thread-9.jsonl",
            ]
            .iter()
            .collect::<std::path::PathBuf>(),
        );
        std::fs::create_dir_all(transcript.parent().expect("parent")).expect("mkdir");
        std::fs::write(
            &transcript,
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"thread-9\",\"cwd\":\"/tmp\"}}\n",
        )
        .expect("write transcript");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        registry.insert_record(session);

        assert!(registry.apply_hook_metadata_with_home(
            "codex",
            &crate::hooks::HookMetadata {
                agent_session_id: Some("thread-9".to_owned()),
                ..crate::hooks::HookMetadata::default()
            },
            Some(temp.path()),
        ));
        let updated = registry.record("codex").expect("record");
        assert_eq!(updated.agent_session_id.as_deref(), Some("thread-9"));
        assert_eq!(
            updated.transcript_path.as_deref(),
            Some(transcript.to_string_lossy().as_ref())
        );
    }

    #[test]
    fn codex_native_titles_promote_and_follow_rename() {
        let temp = tempfile::tempdir().expect("temp");
        let transcript = temp.path().join(
            [
                ".codex",
                "sessions",
                "2026",
                "08",
                "13",
                "rollout-now-thread-9.jsonl",
            ]
            .iter()
            .collect::<std::path::PathBuf>(),
        );
        std::fs::create_dir_all(transcript.parent().expect("parent")).expect("mkdir");
        std::fs::write(
            &transcript,
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"thread-9\",\"cwd\":\"/tmp\"}}\n",
        )
        .expect("write transcript");
        let index = temp.path().join(".codex/session_index.jsonl");
        std::fs::write(
            &index,
            "{\"id\":\"thread-9\",\"thread_name\":\"Repair chat titles\",\"updated_at\":1}\n",
        )
        .expect("write index");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        session.agent_session_id = Some("thread-9".to_owned());
        session.title = "initial vague prompt".to_owned();
        session.title_source = TitleSource::FirstPrompt;
        registry.insert_record(session);

        assert!(registry.apply_hook_metadata_with_home(
            "codex",
            &crate::hooks::HookMetadata::default(),
            Some(temp.path()),
        ));
        let titled = registry.record("codex").expect("record");
        assert_eq!(titled.title, "Repair chat titles");
        assert_eq!(titled.title_source, TitleSource::AgentProvided);

        std::fs::write(
            &index,
            "{\"id\":\"thread-9\",\"thread_name\":\"Repair chat titles\",\"updated_at\":1}\n\
             {\"id\":\"thread-9\",\"thread_name\":\"Chosen with slash rename\",\"updated_at\":2}\n",
        )
        .expect("rename index");
        assert!(registry.apply_hook_metadata_with_home(
            "codex",
            &crate::hooks::HookMetadata::default(),
            Some(temp.path()),
        ));
        assert_eq!(
            registry.record("codex").expect("record").title,
            "Chosen with slash rename"
        );
    }

    #[test]
    fn arbitrary_hook_transcript_paths_never_enter_the_record() {
        let temp = tempfile::tempdir().expect("temp");
        let outside = temp.path().join("outside.jsonl");
        std::fs::write(&outside, "{}\n").expect("write");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        session.agent_session_id = Some("0199f2c4-1a2b-4c3d-8e9f-000000000009".to_owned());
        registry.insert_record(session);

        assert!(!registry.apply_hook_metadata_with_home(
            "claude",
            &crate::hooks::HookMetadata {
                transcript_path: Some(outside.to_string_lossy().into_owned()),
                ..crate::hooks::HookMetadata::default()
            },
            Some(temp.path()),
        ));
        assert!(
            registry
                .record("claude")
                .expect("record")
                .transcript_path
                .is_none()
        );
    }

    #[test]
    fn legacy_arbitrary_transcript_paths_never_feed_generated_titles() {
        let temp = tempfile::tempdir().expect("temp");
        let outside = temp.path().join("outside.jsonl");
        std::fs::write(
            &outside,
            "{\"type\":\"ai-title\",\"aiTitle\":\"untrusted promoted title\"}\n",
        )
        .expect("write");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        session.agent_session_id = Some("0199f2c4-1a2b-4c3d-8e9f-000000000009".to_owned());
        session.transcript_path = Some(outside.to_string_lossy().into_owned());
        session.title = "safe existing title".to_owned();
        session.title_source = TitleSource::FirstPrompt;
        registry.insert_record(session);

        assert!(!registry.apply_hook_metadata_with_home(
            "claude",
            &crate::hooks::HookMetadata::default(),
            Some(temp.path()),
        ));
        let updated = registry.record("claude").expect("record");
        assert_eq!(updated.title, "safe existing title");
        assert_eq!(updated.title_source, TitleSource::FirstPrompt);
    }

    #[test]
    fn a_shell_is_named_after_its_foreground_program_or_directory() {
        let view = |program: Option<&str>, agent: Option<&str>, title: Option<&str>| SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: program.map(str::to_owned),
            foreground_agent: agent.map(str::to_owned),
            terminal_cwd: Some("/work/diri/crates".to_owned()),
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            terminal_title: title.map(str::to_owned),
            id: "shell".to_owned(),
            status: SessionStatus::Idle,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: title.map(str::to_owned),
            title_source: Some(TitleSource::TerminalTitle),
            tail_offset: 0,
            exited: false,
        };
        let mut shell = record("shell");
        shell.cwd = "/work/diri".into();

        // At the prompt, the directory `cd` moved it to; the shell's own
        // OSC title (fish writes "fish ~/w/diri") is not a name.
        fold_session_view(&mut shell, &view(None, None, Some("fish /work/diri")));
        assert_eq!(shell.title, "crates");
        assert_eq!(shell.title_source, TitleSource::TerminalTitle);
        assert_eq!(shell.terminal_cwd.as_deref(), Some("/work/diri/crates"));
        assert_eq!(shell.cwd, "/work/diri", "the launch cwd owns the project");
        assert_eq!(shell.effective_kind(), &AgentKind::SHELL);

        assert_eq!(shell.foreground_program, None, "a prompt runs nothing");
        fold_session_view(&mut shell, &view(Some("vim"), None, Some("notes.md - VIM")));
        assert_eq!(shell.title, "vim");
        assert_eq!(shell.foreground_program.as_deref(), Some("vim"));

        // Claude started by hand: its icon, then its own task title.
        fold_session_view(
            &mut shell,
            &view(Some("claude"), Some("claude-code"), Some("✳ Claude Code")),
        );
        assert_eq!(shell.effective_kind(), &AgentKind::CLAUDE_CODE);
        assert_eq!(shell.kind, AgentKind::SHELL);
        assert_eq!(shell.title, "claude");
        assert_eq!(
            shell.foreground_program, None,
            "an Agent shows its own mark"
        );
        fold_session_view(
            &mut shell,
            &view(
                Some("claude"),
                Some("claude-code"),
                Some("✳ Fix login redirect"),
            ),
        );
        assert_eq!(shell.title, "Fix login redirect");

        // An Agent known only by name: its display name, not its executable,
        // until it titles the terminal itself.
        fold_session_view(
            &mut shell,
            &view(Some("codebuddy-code"), Some("codebuddy"), None),
        );
        assert_eq!(shell.effective_kind(), &AgentKind::new("codebuddy"));
        assert_eq!(shell.title, "CodeBuddy");

        fold_session_view(&mut shell, &view(None, None, None));
        assert_eq!(shell.foreground_agent, None);
        assert_eq!(shell.foreground_program, None);
        assert_eq!(shell.title, "crates");

        shell.title = "Build server".into();
        shell.title_source = TitleSource::UserRename;
        fold_session_view(&mut shell, &view(Some("npm"), None, None));
        assert_eq!(shell.title, "Build server");

        // A remote shell reports nothing and keeps its placeholder.
        let mut remote = record("remote");
        remote.title = "shell".into();
        remote.title_source = TitleSource::Placeholder;
        let mut nothing = view(None, None, None);
        nothing.terminal_cwd = None;
        fold_session_view(&mut remote, &nothing);
        assert_eq!(remote.title_source, TitleSource::Placeholder);
    }

    #[test]
    fn a_shell_serving_a_port_is_named_after_its_address() {
        let port = |port: i64| diri_proto::PortInfo {
            port,
            process_name: "node".to_owned(),
        };
        let view = |program: Option<&str>, ports: Vec<diri_proto::PortInfo>| SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: program.map(str::to_owned),
            foreground_agent: None,
            terminal_cwd: Some("/work/web".to_owned()),
            foreground_ports: ports,
            terminal_progress: None,
            attention_state: None,
            terminal_title: None,
            id: "shell".to_owned(),
            status: SessionStatus::Working,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: None,
            title_source: Some(TitleSource::TerminalTitle),
            tail_offset: 0,
            exited: false,
        };
        let mut shell = record("shell");
        shell.cwd = "/work/web".into();
        // A port the governor found elsewhere in the tree stays put.
        shell.listening_ports = Some(vec![port(6006)]);

        // `npm run dev` before its server listens is just `npm`.
        fold_session_view(&mut shell, &view(Some("npm"), Vec::new()));
        assert_eq!(shell.title, "npm");
        assert_eq!(shell.foreground_ports, None);

        fold_session_view(&mut shell, &view(Some("npm"), vec![port(3000)]));
        assert_eq!(shell.title, "localhost:3000");
        assert_eq!(shell.title_source, TitleSource::TerminalTitle);
        assert_eq!(
            shell.listening_ports,
            Some(vec![port(3000), port(6006)]),
            "the preview link appears with the name, not at the next governor scan"
        );

        // A second server counts; an inspector's ephemeral port does not.
        fold_session_view(
            &mut shell,
            &view(Some("turbo"), vec![port(3000), port(3001), port(50123)]),
        );
        assert_eq!(shell.title, "localhost:3000 +1");

        // The server stops: back to the folder, and its ports leave with it.
        fold_session_view(&mut shell, &view(None, Vec::new()));
        assert_eq!(shell.title, "web");
        assert_eq!(shell.foreground_ports, None);
        assert_eq!(shell.listening_ports, Some(vec![port(6006)]));

        // Only an ephemeral port: named after the program.
        fold_session_view(&mut shell, &view(Some("node"), vec![port(50123)]));
        assert_eq!(shell.title, "node");

        // The user's name wins; the port is still recorded for the link.
        shell.title = "API".into();
        shell.title_source = TitleSource::UserRename;
        fold_session_view(&mut shell, &view(Some("npm"), vec![port(8080)]));
        assert_eq!(shell.title, "API");
        assert!(
            shell
                .listening_ports
                .as_deref()
                .unwrap()
                .contains(&port(8080))
        );

        // A job that exits takes its ports with it.
        let mut exited = view(Some("npm"), vec![port(8080)]);
        exited.exited = true;
        fold_session_view(&mut shell, &exited);
        assert_eq!(shell.foreground_ports, None);
        assert_eq!(shell.listening_ports, Some(vec![port(6006)]));

        // A remote shell is left as it was, whatever a view claims.
        let mut remote = record("remote");
        remote.host = Some("forge".into());
        remote.title = "shell".into();
        remote.title_source = TitleSource::Placeholder;
        let mut serving = view(None, vec![port(3000)]);
        serving.terminal_cwd = None;
        fold_session_view(&mut remote, &serving);
        assert_eq!(remote.title_source, TitleSource::Placeholder);
        assert_eq!(remote.foreground_ports, None);
        assert_eq!(remote.listening_ports, None);
    }

    #[test]
    fn pty_titles_are_filtered_fallbacks_and_never_override_user_renames() {
        let view = SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            terminal_title: None,
            id: "claude".to_owned(),
            status: SessionStatus::Working,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: Some("Repair remote attach".to_owned()),
            title_source: Some(TitleSource::AgentProvided),
            tail_offset: 0,
            exited: false,
        };
        let mut provisional = record("claude");
        provisional.kind = AgentKind::CLAUDE_CODE;
        fold_session_view(&mut provisional, &view);
        assert_eq!(provisional.title, "Repair remote attach");
        assert_eq!(provisional.title_source, TitleSource::TerminalTitle);

        let mut renamed = record("renamed");
        renamed.kind = AgentKind::CLAUDE_CODE;
        renamed.title = "My fixed title".to_owned();
        renamed.title_source = TitleSource::UserRename;
        fold_session_view(&mut renamed, &view);
        assert_eq!(renamed.title, "My fixed title");

        let mut first_prompt = record("first-prompt");
        first_prompt.kind = AgentKind::CODEX;
        first_prompt.title = "Initial vague request".to_owned();
        first_prompt.title_source = TitleSource::FirstPrompt;
        fold_session_view(&mut first_prompt, &view);
        assert_eq!(first_prompt.title, "Repair remote attach");
        assert_eq!(first_prompt.title_source, TitleSource::TerminalTitle);

        let mut captured_prompt = record("captured-prompt");
        captured_prompt.kind = AgentKind::CODEX;
        let prompt_view = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("Implement terminal IME".to_owned()),
            title_source: Some(TitleSource::FirstPrompt),
            ..view.clone()
        };
        fold_session_view(&mut captured_prompt, &prompt_view);
        assert_eq!(captured_prompt.title, "Implement terminal IME");
        assert_eq!(captured_prompt.title_source, TitleSource::FirstPrompt);

        let mut generic = record("generic");
        generic.kind = AgentKind::CODEX;
        generic.cwd = "/work/diri".to_owned();
        let generic_view = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("diri".to_owned()),
            ..view
        };
        fold_session_view(&mut generic, &generic_view);
        assert_eq!(generic.title_source, TitleSource::Placeholder);

        let mut decorated = record("decorated");
        decorated.kind = AgentKind::CLAUDE_CODE;
        let decorated_view = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("✳ Claude Code".to_owned()),
            ..generic_view.clone()
        };
        fold_session_view(&mut decorated, &decorated_view);
        assert_eq!(decorated.title_source, TitleSource::Placeholder);

        decorated.title = "✳ Claude Code".to_owned();
        decorated.title_source = TitleSource::AgentProvided;
        assert!(repair_persisted_agent_title(&mut decorated));
        assert_eq!(decorated.title, AgentKind::CLAUDE_CODE_ID);
        assert_eq!(decorated.title_source, TitleSource::Placeholder);

        let mut non_cursor_status_suffix = record("non-cursor-status-suffix");
        non_cursor_status_suffix.kind = AgentKind::CLAUDE_CODE;
        non_cursor_status_suffix.title = "Release - Ready".to_owned();
        non_cursor_status_suffix.title_source = TitleSource::AgentProvided;
        assert!(!repair_persisted_agent_title(&mut non_cursor_status_suffix));
        assert_eq!(non_cursor_status_suffix.title, "Release - Ready");
        assert_eq!(
            non_cursor_status_suffix.title_source,
            TitleSource::AgentProvided
        );

        let mut cursor = record("cursor");
        cursor.kind = AgentKind::CURSOR;
        let cursor_ready = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("Cursor Agent - \u{2705} Ready".to_owned()),
            title_source: Some(TitleSource::AgentProvided),
            ..generic_view
        };
        fold_session_view(&mut cursor, &cursor_ready);
        assert_eq!(cursor.title_source, TitleSource::Placeholder);

        cursor.title = "Cursor Agent - \u{2705} Ready".to_owned();
        cursor.title_source = TitleSource::AgentProvided;
        let cursor_prompt = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("Fix the cursor session title".to_owned()),
            title_source: Some(TitleSource::FirstPrompt),
            ..cursor_ready.clone()
        };
        fold_session_view(&mut cursor, &cursor_prompt);
        assert_eq!(cursor.title, "Fix the cursor session title");
        assert_eq!(cursor.title_source, TitleSource::FirstPrompt);

        cursor.title = "Fix the cursor session title".to_owned();
        cursor.title_source = TitleSource::FirstPrompt;
        let named_working = SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            title: Some("Cursor Integration Fix - \u{23f3} Working ...".to_owned()),
            title_source: Some(TitleSource::AgentProvided),
            ..cursor_ready
        };
        fold_session_view(&mut cursor, &named_working);
        assert_eq!(cursor.title, "Fix the cursor session title");
        assert_eq!(cursor.title_source, TitleSource::FirstPrompt);
    }

    #[test]
    fn first_prompt_title_survives_a_later_prompt_after_reconnect() {
        let mut session = record("codex-title");
        session.kind = AgentKind::CODEX;
        session.cwd = "/work/lector".into();
        session.title = "make this in a new worktree from main".into();
        session.title_source = TitleSource::FirstPrompt;
        // A newly attached Session has no captured prompt. Its first input can
        // be a follow-up to the conversation whose title was already saved.
        let view = SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            id: session.id.to_string(),
            status: SessionStatus::Working,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: Some("make pr".into()),
            title_source: Some(TitleSource::FirstPrompt),
            terminal_title: Some("Action Required | lector".into()),
            tail_offset: 0,
            exited: false,
        };
        for _ in 0..3 {
            fold_session_view(&mut session, &view);
            assert_eq!(session.title, "make this in a new worktree from main");
            assert_eq!(session.title_source, TitleSource::FirstPrompt);
        }
    }

    #[cfg(unix)]
    #[test]
    fn codex_provider_prompt_refresh_stays_consistent_with_live_records() {
        let temp = tempfile::tempdir().unwrap();
        let config = temp.path().join("codex-profile");
        std::fs::create_dir_all(&config).unwrap();
        let db = rusqlite::Connection::open(config.join("state_5.sqlite")).unwrap();
        db.execute_batch(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT);",
        ).unwrap();
        let original = "make this in a new worktree from main";
        db.execute(
            "INSERT INTO threads VALUES ('thread-1', NULL, ?1, ?1)",
            [original],
        )
        .unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("codex-title");
        session.kind = AgentKind::CODEX;
        session.agent_session_id = Some("thread-1".into());
        session.account_profile = Some(diri_proto::AgentAccountProfile {
            id: "fixture".into(),
            label: "Fixture".into(),
            agent: "codex".into(),
            host: None,
            config_home: config.to_string_lossy().into_owned(),
            is_default: false,
            login_store: None,
        });
        // Reproduce a title already overwritten by an older Engine after
        // adoption, while the provider still knows the actual first prompt.
        session.title = "make pr".into();
        session.title_source = TitleSource::FirstPrompt;
        registry
            .spawn(
                SessionSpec {
                    id: "codex-title".into(),
                    pty: crate::PtySpec::new(vec!["/bin/cat".into()], "/tmp"),
                    manifest_id: "codex".into(),
                    authority: crate::Authority::ProcessOnly,
                    logs_dir: temp.path().join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                session,
            )
            .unwrap();
        registry.sessions["codex-title"]
            .paste_text("make pr")
            .unwrap();
        assert_eq!(
            registry.sessions["codex-title"].view().title.as_deref(),
            Some("make pr")
        );

        for pass in 0..3 {
            // Exercise the refresh and watcher independently, without waiting
            // on their production timers. Both publish session.updated.
            registry.native_title_refresh_at = None;
            let requests = registry.native_title_refresh_requests().unwrap();
            assert_eq!(requests.len(), 1);
            let refreshed = registry.apply_native_title_refreshes(scan_native_title_refreshes(
                requests,
                &mut HashMap::new(),
            ));
            assert_eq!(refreshed.len(), usize::from(pass == 0));
            for (_, record) in &refreshed {
                assert_eq!(record.title, original);
            }
            assert_eq!(registry.record("codex-title").unwrap().title, original);
            assert_eq!(registry.records()[0].title, original);
            for (_, record) in registry.changed_since(&mut HashMap::new()) {
                assert_eq!(record.title, original);
            }
            registry.persist_now().unwrap();
            let mut restored = Registry::new(engine(), temp.path().join("state.json"));
            restored.load().unwrap();
            assert_eq!(restored.record("codex-title").unwrap().title, original);
        }
        registry
            .terminate("codex-title", std::time::Duration::from_secs(1))
            .unwrap();
    }

    #[test]
    fn codex_transient_terminal_titles_never_name_a_conversation() {
        for title in [
            "Action Required | dirijor",
            "renaming... ⠂ | dirijor",
            "Untitled",
        ] {
            let mut session = record("codex-title");
            session.cwd = "/work/dirijor".into();
            session.kind = AgentKind::CODEX;
            session.title = "Fix chat naming".into();
            session.title_source = TitleSource::FirstPrompt;
            let view = SessionView {
                ran: None,
                remote_connection: None,
                foreground_program: None,
                foreground_agent: None,
                terminal_cwd: None,
                foreground_ports: Vec::new(),
                terminal_progress: None,
                attention_state: None,
                terminal_title: None,
                id: session.id.to_string(),
                status: SessionStatus::Working,
                status_evidence: None,
                needs_input: None,
                last_turn_completed_at: None,
                title: Some(title.into()),
                title_source: Some(TitleSource::AgentProvided),
                tail_offset: 0,
                exited: false,
            };
            fold_session_view(&mut session, &view);
            assert_eq!(session.title, "Fix chat naming", "OSC title: {title}");
        }
    }

    #[test]
    fn codex_names_follow_terminal_updates_until_a_native_or_manual_name_arrives() {
        let mut session = record("codex-title");
        session.kind = AgentKind::CODEX;
        session.cwd = "/work/anara".into();
        let mut view = SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            id: session.id.to_string(),
            status: SessionStatus::Working,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: Some("hey astra, check anara seo, fix it".into()),
            title_source: Some(TitleSource::FirstPrompt),
            terminal_title: Some("renaming... ⠋ | anara".into()),
            tail_offset: 0,
            exited: false,
        };
        fold_session_view(&mut session, &view);
        assert_eq!(session.title, "hey astra, check anara seo, fix it");
        assert_eq!(session.title_source, TitleSource::FirstPrompt);

        for (osc, expected) in [
            ("⠋ Repair Anara SEO | anara", "Repair Anara SEO"),
            ("[ ! ] Action Required | anara", "Repair Anara SEO"),
            ("renaming… ⠙ | anara", "Repair Anara SEO"),
            ("Untitled", "Repair Anara SEO"),
            ("⠙ Audit search indexing | anara", "Audit search indexing"),
        ] {
            view.terminal_title = Some(osc.into());
            fold_session_view(&mut session, &view);
            assert_eq!(session.title, expected);
            assert_eq!(session.title_source, TitleSource::TerminalTitle);
        }

        session.agent_session_id = Some("thread-1".into());
        assert!(apply_native_title(
            &mut session,
            "Full native conversation name"
        ));
        view.terminal_title = Some("Full native convers… | anara".into());
        fold_session_view(&mut session, &view);
        assert_eq!(session.title, "Full native conversation name");
        assert_eq!(session.title_source, TitleSource::AgentProvided);

        assert!(apply_native_title(&mut session, "Ready"));
        fold_session_view(&mut session, &view);
        assert_eq!(
            session.title, "Ready",
            "native names are literal conversation data"
        );

        for source in [TitleSource::UserRename, TitleSource::DirijorAssigned] {
            session.title = "My chosen name".into();
            session.title_source = source;
            fold_session_view(&mut session, &view);
            assert!(!apply_native_title(&mut session, "A later native name"));
            assert_eq!(session.title, "My chosen name");
        }
    }

    #[cfg(unix)]
    #[test]
    fn codex_terminal_input_names_a_session_before_the_first_idle_observation() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut record = record("terminal-input-title");
        record.kind = AgentKind::CODEX;
        registry
            .spawn(
                SessionSpec {
                    id: "terminal-input-title".into(),
                    pty: crate::PtySpec::new(
                        vec![
                            "/bin/sh".into(),
                            "-c".into(),
                            "read -r prompt; read -r done; printf fixture-exit; exit 0".into(),
                        ],
                        "/tmp",
                    ),
                    manifest_id: "codex".into(),
                    authority: crate::Authority::ScreenPrimary,
                    logs_dir: temp.path().join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                record,
            )
            .unwrap();
        let session = &registry.sessions["terminal-input-title"];
        assert_eq!(session.status(), SessionStatus::Starting);
        session
            .write_input(b"\x1b[200~Fix chat naming\x1b[201~")
            .unwrap();
        session.write_input(b"\r").unwrap();
        let record = registry.record("terminal-input-title").unwrap();
        assert_eq!(record.title, "Fix chat naming");
        assert_eq!(record.title_source, TitleSource::FirstPrompt);
        // Do not leave a live shell for Session::drop: Drop stops its reader
        // before kill/wait, which can strand a macOS exiting child with unread
        // PTY bytes. Ask this fixture to finish while its normal pump still
        // drains output and reaps concurrently, then drop only after observed exit.
        let session = &registry.sessions["terminal-input-title"];
        session.write_input(b"fixture complete\r").unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while !session.view().exited {
            assert!(
                std::time::Instant::now() < deadline,
                "title fixture did not drain and exit"
            );
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }

    #[cfg(unix)]
    #[test]
    fn quiet_natural_exit_reaches_disk_without_a_title_or_turn_change() {
        // A shell command that exits without ever changing its title or
        // completing an Agent turn used to leave the registry clean: the exit
        // facts lived only in memory, and the next restart reported the
        // session as lost to a daemon restart instead of its real exit code.
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), state.clone());
        registry
            .spawn(
                SessionSpec {
                    id: "quiet-exit".into(),
                    pty: crate::PtySpec::new(
                        vec!["/bin/sh".into(), "-c".into(), "exit 3".into()],
                        "/tmp",
                    ),
                    manifest_id: "shell".into(),
                    authority: crate::Authority::ProcessOnly,
                    logs_dir: temp.path().join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                record("quiet-exit"),
            )
            .unwrap();
        registry.persist_now().unwrap();
        assert!(!registry.dirty);

        let mut published = HashMap::new();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        // Break on the watcher's own fold, not on `record()`: the exit must
        // be the change `changed_since` observed, or persistence was not its
        // doing.
        let exit = loop {
            let folded =
                registry
                    .changed_since(&mut published)
                    .into_iter()
                    .find_map(|(_, record)| match record.status {
                        SessionStatus::Exited(exit) => Some(exit),
                        _ => None,
                    });
            if let Some(exit) = folded {
                break exit;
            }
            assert!(std::time::Instant::now() < deadline, "child never exited");
            std::thread::sleep(std::time::Duration::from_millis(10));
        };
        assert_eq!(exit.reason, diri_proto::ExitReason::Exited);
        assert_eq!(exit.code, Some(3));
        assert!(
            !registry.dirty,
            "an observed exit is written immediately, not left to the debounced flusher"
        );
        let before = registry.record("quiet-exit").unwrap();
        assert_eq!(before.title, "test");
        assert_eq!(before.title_source, TitleSource::Placeholder);
        assert!(before.last_turn_completed_at.is_none());
        let on_disk = std::fs::read_to_string(&state).unwrap();
        assert!(
            on_disk.contains("\"exited\"") && on_disk.contains("\"code\":3"),
            "the exit code must already be on disk before any flush: {on_disk}"
        );

        // Observing the same exit again is not a new persistence trigger.
        let written = std::fs::metadata(&state).unwrap().modified().unwrap();
        published.clear();
        registry.changed_since(&mut published);
        assert!(
            !registry.dirty,
            "an unchanged exit must not rewrite the state file"
        );
        assert_eq!(
            std::fs::metadata(&state).unwrap().modified().unwrap(),
            written
        );

        let mut restored = Registry::new(engine(), state);
        restored.load().unwrap();
        let restored = restored.record("quiet-exit").unwrap();
        assert_eq!(restored.status, SessionStatus::Exited(exit));
        registry
            .terminate("quiet-exit", std::time::Duration::from_secs(1))
            .ok();
    }

    #[cfg(unix)]
    #[test]
    fn a_pinned_run_releases_before_its_session_id_can_be_reused() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let spec = SessionSpec {
            id: "pinned".into(),
            pty: crate::PtySpec::new(vec!["/bin/cat".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: crate::Authority::ProcessOnly,
            logs_dir: temp.path().join("logs"),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        registry.spawn(spec, record("pinned")).unwrap();
        let pinned = registry.pin("pinned").unwrap();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (released_tx, released_rx) = std::sync::mpsc::channel();
        let stop = std::thread::spawn(move || {
            entered_tx.send(()).unwrap();
            registry.forget("pinned");
            released_tx.send(()).unwrap();
        });
        entered_rx.recv().unwrap();
        assert!(released_rx.recv_timeout(Duration::from_millis(50)).is_err());
        drop(pinned);
        released_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        stop.join().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn respawn_never_replaces_a_live_or_launching_session() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let spec = || SessionSpec {
            id: "live".into(),
            pty: crate::PtySpec::new(
                vec!["/bin/sh".into(), "-c".into(), "read -r x".into()],
                "/tmp",
            ),
            manifest_id: "shell".into(),
            authority: crate::Authority::ProcessOnly,
            logs_dir: temp.path().join("logs"),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        registry.spawn(spec(), record("live")).unwrap();
        let pid = registry.sessions["live"].child_pid();
        let error = registry.respawn(spec()).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AlreadyExists);
        let error = registry.spawn(spec(), record("live")).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AlreadyExists);
        assert_eq!(
            registry.sessions["live"].child_pid(),
            pid,
            "the live incarnation keeps its process"
        );
        registry
            .terminate("live", std::time::Duration::from_secs(1))
            .unwrap();

        registry.pending_launches.insert("live".into());
        let error = registry.respawn(spec()).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AlreadyExists);
        let error = registry.spawn(spec(), record("live")).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AlreadyExists);
        assert!(!registry.sessions.contains_key("live"));
    }

    #[cfg(unix)]
    #[test]
    fn codex_pty_names_update_even_after_the_first_prompt_was_captured() {
        let temp = tempfile::tempdir().unwrap();
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("pty-title");
        session.kind = AgentKind::CODEX;
        session.cwd = "/tmp".into();
        registry.spawn(SessionSpec {
            id: "pty-title".into(),
            pty: crate::PtySpec::new(vec!["/bin/sh".into(), "-c".into(),
                "read -r prompt; printf '\\033]0;Repair chat naming | tmp\\007'; read -r next; printf '\\033]0;Verify chat naming | tmp\\007'; read -r end".into()], "/tmp"),
            manifest_id: "codex".into(),
            authority: crate::Authority::ProcessOnly,
            logs_dir: temp.path().join("logs"),
            holder: None,
            remote: None,
            defer_launch: false,
        }, session).unwrap();
        let mut published = HashMap::new();
        for (input, expected) in [
            ("please fix these titles", "Repair chat naming"),
            ("verify it", "Verify chat naming"),
        ] {
            registry.sessions["pty-title"]
                .send_text(input, true)
                .unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            loop {
                registry.changed_since(&mut published);
                if registry.record("pty-title").unwrap().title == expected {
                    break;
                }
                assert!(
                    std::time::Instant::now() < deadline,
                    "title never reached {expected}"
                );
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            assert_eq!(
                registry.sessions["pty-title"].view().title_source,
                Some(TitleSource::FirstPrompt)
            );
            assert_eq!(
                registry.record("pty-title").unwrap().title_source,
                TitleSource::TerminalTitle
            );
        }
        registry
            .terminate("pty-title", std::time::Duration::from_secs(1))
            .unwrap();
    }

    #[test]
    fn codex_stuck_persisted_titles_recover_and_remain_updateable() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state.json");
        let mut registry = Registry::new(engine(), state.clone());
        for (id, title) in [
            ("pending", "renaming... ⠋ | anara"),
            ("action", "Action Required | anara"),
            ("empty", "Untitled"),
            ("named", "⠙ Repair SEO | anara"),
            ("plain", "Repair SEO"),
        ] {
            let mut session = record(id);
            session.kind = AgentKind::CODEX;
            session.cwd = "/work/anara".into();
            session.title = title.into();
            session.title_source = TitleSource::AgentProvided;
            registry.insert_record(session);
        }
        let mut manual = record("manual");
        manual.kind = AgentKind::CODEX;
        manual.title = "Untitled".into();
        manual.title_source = TitleSource::UserRename;
        registry.insert_record(manual);
        registry.persist_now().unwrap();
        let mut restored = Registry::new(engine(), state);
        restored.load().unwrap();
        for id in ["pending", "action", "empty"] {
            assert_eq!(
                restored.record(id).unwrap().title_source,
                TitleSource::Placeholder
            );
        }
        for id in ["named", "plain"] {
            let session = restored.record(id).unwrap();
            assert_eq!(session.title, "Repair SEO");
            assert_eq!(session.title_source, TitleSource::TerminalTitle);
        }
        assert_eq!(restored.record("manual").unwrap().title, "Untitled");
    }

    #[test]
    fn codex_saved_prompt_fallback_never_replaces_a_real_name() {
        let fallback = crate::history::ProviderTitle {
            title: "hey astra can you fix these titles".into(),
            source: TitleSource::FirstPrompt,
        };
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        assert!(apply_provider_title(&mut session, &fallback));
        assert_eq!(session.title_source, TitleSource::FirstPrompt);
        session.title_source = TitleSource::AgentProvided;
        assert!(apply_provider_title(&mut session, &fallback));
        assert_eq!(session.title_source, TitleSource::FirstPrompt);
        for source in [
            TitleSource::TerminalTitle,
            TitleSource::AgentProvided,
            TitleSource::UserRename,
            TitleSource::DirijorAssigned,
        ] {
            session.title = "Repair chat naming".into();
            session.title_source = source;
            assert!(!apply_provider_title(&mut session, &fallback));
            assert_eq!(session.title, "Repair chat naming");
        }
    }

    #[cfg(unix)]
    #[test]
    fn codex_prompt_titles_stay_stable_across_native_refresh_and_live_views() {
        for resumed in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let mut registry = Registry::new(engine(), temp.path().join("state.json"));
            let mut record = record("stable-prompt");
            record.kind = AgentKind::CODEX;
            record.agent_session_id = Some("thread-9".into());
            if resumed {
                record.title = "Original conversation prompt".into();
                record.title_source = TitleSource::FirstPrompt;
            }
            registry
                .spawn(
                    SessionSpec {
                        id: "stable-prompt".into(),
                        pty: crate::PtySpec::new(
                            vec!["/bin/sh".into(), "-c".into(), "cat >/dev/null".into()],
                            "/tmp",
                        ),
                        manifest_id: "codex".into(),
                        authority: crate::Authority::ProcessOnly,
                        logs_dir: temp.path().join("logs"),
                        holder: None,
                        remote: None,
                        defer_launch: false,
                    },
                    record,
                )
                .unwrap();
            registry.sessions["stable-prompt"]
                .send_text("Current terminal prompt", true)
                .unwrap();
            let expected = if resumed {
                "Original conversation prompt"
            } else {
                "Current terminal prompt"
            };
            let mut published = HashMap::new();
            registry.changed_since(&mut published);
            assert_eq!(registry.record("stable-prompt").unwrap().title, expected);

            for pass in 0..4 {
                let updates =
                    registry.apply_native_title_refreshes(vec![NativeTitleRefreshResult {
                        request: NativeTitleRefreshRequest {
                            account_profile: None,
                            id: "stable-prompt".into(),
                            kind: AgentKind::CODEX,
                            cwd: "/tmp".into(),
                            agent_session_id: "thread-9".into(),
                            transcript_path: None,
                        },
                        title: Some(crate::history::ProviderTitle {
                            title: "Original conversation prompt".into(),
                            source: TitleSource::FirstPrompt,
                        }),
                    }]);
                let expected = "Original conversation prompt";
                if resumed || pass > 0 {
                    assert!(updates.is_empty(), "unchanged metadata republished a title");
                } else {
                    assert_eq!(updates.len(), 1);
                    assert_eq!(updates[0].1.title, expected);
                }
                assert_eq!(registry.record("stable-prompt").unwrap().title, expected);
                assert_eq!(registry.records()[0].title, expected);
                // Force a watcher publication, including the live view fold.
                published.clear();
                let updates = registry.changed_since(&mut published);
                assert_eq!(updates[0].1.title, expected);
            }
            registry
                .terminate("stable-prompt", std::time::Duration::from_secs(1))
                .unwrap();
        }
    }

    #[test]
    fn native_title_updates_follow_the_provider_but_respect_diri_renames() {
        let mut session = record("codex");
        session.kind = AgentKind::CODEX;
        session.title = "first prompt".into();
        session.title_source = TitleSource::FirstPrompt;

        assert!(apply_native_title(&mut session, "Generated title"));
        assert_eq!(session.title, "Generated title");
        assert_eq!(session.title_source, TitleSource::AgentProvided);

        assert!(apply_native_title(&mut session, "Chosen with slash rename"));
        assert_eq!(session.title, "Chosen with slash rename");

        session.title = "Diri sidebar rename".into();
        session.title_source = TitleSource::UserRename;
        assert!(!apply_native_title(&mut session, "Provider changed again"));
        assert_eq!(session.title, "Diri sidebar rename");
    }

    /// A live view whose terminal reports `title` as its OSC title.
    fn titled_view(id: &str, title: &str) -> SessionView {
        SessionView {
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            terminal_title: Some(title.to_owned()),
            id: id.to_owned(),
            status: SessionStatus::Working,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: Some(title.to_owned()),
            title_source: Some(TitleSource::AgentProvided),
            tail_offset: 0,
            exited: false,
            ran: None,
        }
    }

    #[test]
    fn an_agent_names_its_session_over_automatic_titles_but_never_over_explicit_ones() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("claude");
        session.kind = AgentKind::CLAUDE_CODE;
        session.title = "can you look at the login redirect".into();
        session.title_source = TitleSource::FirstPrompt;
        registry.insert_record(session);

        // The first prompt is replaced, in the one shape every Agent name has.
        assert_eq!(
            registry
                .name_by_agent("claude", "Fix Login redirect", false)
                .unwrap(),
            AgentNaming::Named("fix-login-redirect".into())
        );
        let named = registry.record("claude").unwrap().clone();
        assert_eq!(named.title_source, TitleSource::AgentNamed);
        assert_eq!(
            registry
                .name_by_agent("claude", "fix-login-redirect", false)
                .unwrap(),
            AgentNaming::Unchanged("fix-login-redirect".into())
        );
        assert!(matches!(
            registry.name_by_agent("claude", "claude", false).unwrap(),
            AgentNaming::Invalid(_)
        ));

        // Automatic titles never replace the Agent's own name.
        let mut record = named.clone();
        assert!(!apply_native_title(
            &mut record,
            "Investigate login redirect bug"
        ));
        assert!(!apply_provider_title(
            &mut record,
            &crate::history::ProviderTitle {
                title: "a later prompt".into(),
                source: TitleSource::FirstPrompt,
            }
        ));
        fold_session_view(&mut record, &titled_view("claude", "✳ Claude Code: other"));
        assert_eq!(record.title, "fix-login-redirect");
        assert_eq!(record.title_source, TitleSource::AgentNamed);

        // A new task, a new name.
        assert_eq!(
            registry
                .name_by_agent("claude", "audit-session-names", false)
                .unwrap(),
            AgentNaming::Named("audit-session-names".into())
        );

        // The user's name wins and stays.
        registry.rename("claude", "My login work").unwrap();
        assert_eq!(
            registry
                .name_by_agent("claude", "something-else", false)
                .unwrap(),
            AgentNaming::Explicit("My login work".into())
        );
        assert_eq!(registry.record("claude").unwrap().title, "My login work");

        // Unless the user asks the Agent for a name: kept as written, and
        // explicit from then on.
        assert_eq!(
            registry
                .name_by_agent("claude", "  Release prep: v2 ", true)
                .unwrap(),
            AgentNaming::Named("Release prep: v2".into())
        );
        let explicit = registry.record("claude").unwrap();
        assert_eq!(explicit.title_source, TitleSource::DirijorAssigned);
        assert_eq!(
            registry
                .name_by_agent("claude", "other-task", false)
                .unwrap(),
            AgentNaming::Explicit("Release prep: v2".into())
        );
    }

    #[test]
    fn a_forked_agent_may_rename_its_fork_title_but_automatic_titles_may_not() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut fork = record("fork");
        fork.kind = AgentKind::CLAUDE_CODE;
        name_fork(&mut fork, "fix-login-redirect");
        assert_eq!(fork.title, "Fork of fix-login-redirect");
        assert_eq!(fork.title_source, TitleSource::Forked);

        // Automatic titles keep off it, as they do off Diri's own names.
        let mut automatic = fork.clone();
        assert!(!apply_native_title(
            &mut automatic,
            "Investigate login redirect"
        ));
        assert!(!apply_provider_title(
            &mut automatic,
            &crate::history::ProviderTitle {
                title: "a later prompt".into(),
                source: TitleSource::FirstPrompt,
            }
        ));
        fold_session_view(&mut automatic, &titled_view("fork", "✳ Claude Code: other"));
        assert_eq!(automatic.title, "Fork of fix-login-redirect");
        assert_eq!(automatic.title_source, TitleSource::Forked);
        let mut shell = fork.clone();
        shell.kind = AgentKind::SHELL;
        fold_session_view(&mut shell, &titled_view("fork", "vim notes.md"));
        assert_eq!(shell.title_source, TitleSource::Forked);

        // The forked Agent names itself after its new task.
        registry.insert_record(fork);
        assert_eq!(
            registry
                .name_by_agent("fork", "audit-redirect-tests", false)
                .unwrap(),
            AgentNaming::Named("audit-redirect-tests".into())
        );
        assert_eq!(
            registry.record("fork").unwrap().title_source,
            TitleSource::AgentNamed
        );

        // The user's name still wins over the Agent's.
        registry.rename("fork", "Redirect follow-up").unwrap();
        assert_eq!(
            registry.name_by_agent("fork", "other-task", false).unwrap(),
            AgentNaming::Explicit("Redirect follow-up".into())
        );

        // A fork the user renamed before the Agent named it stays the user's.
        let mut renamed = record("renamed-fork");
        name_fork(&mut renamed, "source");
        registry.insert_record(renamed);
        registry.rename("renamed-fork", "Mine").unwrap();
        assert_eq!(
            registry
                .name_by_agent("renamed-fork", "agent-name", false)
                .unwrap(),
            AgentNaming::Explicit("Mine".into())
        );
    }

    #[test]
    fn a_parent_given_name_is_explicit_to_the_child_agent() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut child = record("child");
        child.title = "Review the parser".into();
        child.title_source = TitleSource::DirijorAssigned;
        registry.insert_record(child);
        assert_eq!(
            registry
                .name_by_agent("child", "parser-review", false)
                .unwrap(),
            AgentNaming::Explicit("Review the parser".into())
        );
    }

    #[test]
    fn a_cursor_status_title_does_not_block_the_first_prompt_hook() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("cursor");
        session.kind = AgentKind::CURSOR;
        session.title = "Cursor Agent - \u{2705} Ready".to_owned();
        session.title_source = TitleSource::AgentProvided;
        registry.insert_record(session);

        assert!(registry.apply_hook_metadata(
            "cursor",
            &crate::hooks::HookMetadata {
                first_prompt_title: Some("Rename cursor chats from the first prompt".into()),
                ..crate::hooks::HookMetadata::default()
            }
        ));

        let updated = registry.record("cursor").expect("record");
        assert_eq!(updated.title, "Rename cursor chats from the first prompt");
        assert_eq!(updated.title_source, TitleSource::FirstPrompt);
    }

    #[test]
    fn a_cursor_generated_meta_title_promotes_over_the_first_prompt() {
        let temp = tempfile::tempdir().expect("temp");
        let home = temp.path();
        let cwd = "/Users/alex/GitHub/diri";
        let id = "11111fcb-7655-4342-8b2f-88068c650200";
        let transcripts = home
            .join(".cursor/projects")
            .join("Users-alex-GitHub-diri")
            .join("agent-transcripts")
            .join(id);
        std::fs::create_dir_all(&transcripts).expect("transcripts");
        std::fs::write(transcripts.join(format!("{id}.jsonl")), "{}\n").expect("jsonl");
        let meta_dir = home.join(".cursor/chats/workspace").join(id);
        std::fs::create_dir_all(&meta_dir).expect("meta");
        std::fs::write(
            meta_dir.join("meta.json"),
            format!(
                r#"{{"schemaVersion":1,"createdAtMs":5000,"title":"Cursor Integration Fix","cwd":"{cwd}"}}"#
            ),
        )
        .expect("meta");

        let mut session = record("cursor");
        session.kind = AgentKind::CURSOR;
        session.cwd = cwd.into();
        session.title = "on another pr created from main".into();
        session.title_source = TitleSource::FirstPrompt;
        session.created_at = DateMillis(4_000.0);
        let conversation = crate::history::cursor_conversation(
            home,
            &session.cwd,
            session.agent_session_id.as_deref(),
            session.created_at.0,
            &HashSet::new(),
        )
        .expect("conversation");
        apply_cursor_conversation(&mut session, conversation);
        assert_eq!(session.title, "Cursor Integration Fix");
        assert_eq!(session.title_source, TitleSource::AgentProvided);
        assert_eq!(session.agent_session_id.as_deref(), Some(id));
    }

    #[test]
    fn remote_cursor_metadata_never_reads_the_local_store() {
        let temp = tempfile::tempdir().expect("temp");
        let home = temp.path();
        let cwd = "/srv/diri";
        let id = "11111fcb-7655-4342-8b2f-88068c650200";
        let transcripts = home
            .join(".cursor/projects")
            .join(crate::history::cursor_project_slug(cwd))
            .join("agent-transcripts")
            .join(id);
        std::fs::create_dir_all(&transcripts).expect("transcripts");
        std::fs::write(transcripts.join(format!("{id}.jsonl")), "{}\n").expect("jsonl");
        let meta_dir = home.join(".cursor/chats/workspace").join(id);
        std::fs::create_dir_all(&meta_dir).expect("meta");
        std::fs::write(
            meta_dir.join("meta.json"),
            format!(
                r#"{{"schemaVersion":1,"createdAtMs":5000,"title":"Local conversation","cwd":"{cwd}"}}"#
            ),
        )
        .expect("meta");

        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut session = record("remote-cursor");
        session.kind = AgentKind::CURSOR;
        session.cwd = cwd.into();
        session.host = Some("forge".into());
        registry.insert_record(session);

        assert!(registry.apply_hook_metadata_with_home(
            "remote-cursor",
            &crate::hooks::HookMetadata {
                agent_session_id: Some(id.into()),
                first_prompt_title: Some("Remote prompt".into()),
                ..crate::hooks::HookMetadata::default()
            },
            Some(home),
        ));

        let updated = registry.record("remote-cursor").expect("record");
        assert_eq!(updated.title, "Remote prompt");
        assert_eq!(updated.title_source, TitleSource::FirstPrompt);
        assert_eq!(updated.transcript_path, None);
    }

    #[test]
    fn completed_turn_time_folds_into_attention_state() {
        let mut session = record("completed");
        session.kind = AgentKind::CLAUDE_CODE;
        session.status = SessionStatus::Working;
        let view = SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: None,
            foreground_agent: None,
            terminal_cwd: None,
            foreground_ports: Vec::new(),
            terminal_progress: None,
            attention_state: None,
            terminal_title: None,
            id: "completed".to_owned(),
            status: SessionStatus::Idle,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: Some(DateMillis(2_000.0)),
            title: None,
            title_source: None,
            tail_offset: 0,
            exited: false,
        };

        fold_session_status(&mut session, &view);

        assert_eq!(session.last_turn_completed_at, Some(DateMillis(2_000.0)));
        assert_eq!(session.attention(), diri_proto::AttentionLevel::DoneUnseen);
    }

    /// A holder lost across a reboot was ended by the computer, not by
    /// Diri: every session nothing has touched since boot says so, while
    /// one that ran this boot (resumed, still reporting) was ended by Diri
    /// restarting. Without a boot time nothing is blamed on the computer.
    #[test]
    fn a_lost_session_from_an_earlier_boot_ended_with_the_computer() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let boot = DateMillis(10_000.0);
        let mut before = record("before");
        before.created_at = DateMillis(1_000.0);
        before.updated_at = DateMillis(9_000.0);
        let mut resumed = record("resumed");
        resumed.created_at = DateMillis(1_000.0);
        resumed.updated_at = DateMillis(11_000.0);
        let mut turned = record("turned");
        turned.updated_at = DateMillis(2_000.0);
        turned.last_turn_completed_at = Some(DateMillis(12_000.0));
        let mut done = record("done");
        done.status = SessionStatus::Exited(ExitInfo {
            reason: ExitReason::Exited,
            code: Some(0),
            signal: None,
            system_restart: false,
            interrupted: false,
        });
        for record in [before, resumed, turned, done] {
            registry.records.insert(record.id.0.clone(), record);
        }

        registry.reap_orphans(0, Some(boot));

        let exit = |id: &str| match registry.record(id).expect("record").status {
            SessionStatus::Exited(info) => info,
            other => panic!("{id}: {other:?}"),
        };
        assert_eq!(exit("before"), ExitInfo::restart(true));
        assert_eq!(exit("resumed"), ExitInfo::restart(false));
        assert_eq!(exit("turned"), ExitInfo::restart(false));
        assert_eq!(exit("done").reason, ExitReason::Exited, "already ended");

        let mut unknown_boot = Registry::new(engine(), temp.path().join("other.json"));
        let mut old = record("old");
        old.updated_at = DateMillis(1.0);
        unknown_boot.records.insert(old.id.0.clone(), old);
        unknown_boot.reap_orphans(0, None);
        assert_eq!(
            unknown_boot.record("old").expect("record").status,
            SessionStatus::Exited(ExitInfo::restart(false))
        );
    }

    /// A reboot takes every Holder with it. The directory a terminal had
    /// `cd`'d to must outlive that: through the state file, through a first
    /// live view that has not sampled a directory yet (an adopted Holder),
    /// and into the exit that offers to bring the terminal back.
    #[test]
    fn a_terminal_keeps_its_last_directory_across_a_reboot() {
        let temp = tempfile::tempdir().expect("temp");
        let state = temp.path().join("state.json");
        let mut shell = record("shell");
        shell.status = SessionStatus::Idle;
        shell.terminal_cwd = Some("/work/diri/crates".into());
        let mut before = Registry::new(engine(), &state);
        before.insert_record(shell);
        before.persist_now().expect("persist");

        let mut after = Registry::new(engine(), &state);
        after.load().expect("load");
        let mut adopted = after.record("shell").expect("record");
        let unsampled = SessionView {
            ran: None,
            remote_connection: None,
            foreground_program: None,
            foreground_ports: Vec::new(),
            foreground_agent: None,
            terminal_cwd: None,
            terminal_progress: None,
            attention_state: None,
            terminal_title: None,
            id: "shell".to_owned(),
            status: SessionStatus::Idle,
            status_evidence: None,
            needs_input: None,
            last_turn_completed_at: None,
            title: None,
            title_source: None,
            tail_offset: 0,
            exited: false,
        };
        fold_session_view(&mut adopted, &unsampled);
        assert_eq!(adopted.terminal_cwd.as_deref(), Some("/work/diri/crates"));

        after.reap_orphans(0, None);
        let lost = after.record("shell").expect("record");
        assert!(matches!(
            lost.status,
            SessionStatus::Exited(ExitInfo {
                reason: ExitReason::DaemonRestart,
                ..
            })
        ));
        assert_eq!(lost.terminal_cwd.as_deref(), Some("/work/diri/crates"));
        assert_eq!(lost.resumability, Resumability::Resumable);
        assert!(lost.can_resume());
    }

    /// Typing `exit` closes a terminal for good, as it would a terminal tab;
    /// anything else that ended its shell leaves it restartable. Remote
    /// shells and Agents keep their own rules.
    #[test]
    fn only_a_terminal_that_did_not_close_itself_restarts() {
        let engine = engine();
        let exited = |reason, code| {
            let mut shell = record("shell");
            shell.status = SessionStatus::Exited(ExitInfo {
                reason,
                code,
                signal: None,
                system_restart: false,
                interrupted: false,
            });
            shell
        };
        for (reason, code, expected) in [
            (ExitReason::Exited, Some(0), Resumability::NotResumable),
            (ExitReason::Exited, Some(1), Resumability::Resumable),
            (ExitReason::Signaled, None, Resumability::Resumable),
            (ExitReason::DaemonRestart, None, Resumability::Resumable),
            (ExitReason::External, None, Resumability::Resumable),
            (ExitReason::Archived, None, Resumability::Resumable),
        ] {
            let mut shell = exited(reason, code);
            fold_record_lifecycle(&engine, &mut shell);
            assert_eq!(shell.resumability, expected, "{reason:?} {code:?}");
        }
        // A restarted terminal that is then closed by hand still closes.
        let mut restarted = exited(ExitReason::Exited, Some(0));
        restarted.resumability = Resumability::Resumable;
        fold_record_lifecycle(&engine, &mut restarted);
        assert_eq!(restarted.resumability, Resumability::NotResumable);

        let mut remote = exited(ExitReason::DaemonRestart, None);
        remote.host = Some("forge".into());
        fold_record_lifecycle(&engine, &mut remote);
        assert_eq!(remote.resumability, Resumability::NotResumable);

        let mut agent = exited(ExitReason::DaemonRestart, None);
        agent.kind = AgentKind::new("amp");
        fold_record_lifecycle(&engine, &mut agent);
        assert_eq!(
            agent.resumability,
            Resumability::NotResumable,
            "an Agent without a resumable conversation is untouched"
        );
    }

    /// A terminal moved to another worktree restarts in that checkout, not in
    /// a directory of the one it left.
    #[test]
    fn a_terminal_moved_to_another_worktree_forgets_its_old_directory() {
        let temp = tempfile::tempdir().expect("temp");
        let mut registry = Registry::new(engine(), temp.path().join("state.json"));
        let mut shell = record("s_move");
        shell.cwd = "/repo/main".into();
        shell.terminal_cwd = Some("/repo/main/src".into());
        registry.records.insert("s_move".into(), shell);
        let moved = registry
            .reparent_worktree("s_move", "/repo/feature".into(), Some("feature".into()))
            .expect("move");
        assert_eq!(moved.cwd, "/repo/feature");
        assert_eq!(moved.terminal_cwd, None);
    }

    /// A `cd` is written to disk even when it does not rename the tab: a
    /// renamed terminal, or two directories with the same last component.
    #[cfg(unix)]
    #[test]
    fn a_cd_reaches_the_state_file_without_a_new_title() {
        let temp = tempfile::tempdir().expect("temp");
        let root = temp.path().canonicalize().expect("root");
        std::fs::create_dir_all(root.join("sub")).expect("sub");
        let mut registry = Registry::new(engine(), root.join("state.json"));
        let mut shell = record("shell");
        shell.cwd = root.to_string_lossy().into_owned();
        shell.title = "Build server".into();
        shell.title_source = TitleSource::UserRename;
        registry
            .spawn(
                SessionSpec {
                    id: "shell".into(),
                    pty: crate::pty::PtySpec::new(vec!["/bin/sh".into(), "-i".into()], &root)
                        .env("PS1", "$ ")
                        .size(80, 24),
                    manifest_id: AgentKind::SHELL_ID.into(),
                    authority: crate::status::Authority::ProcessOnly,
                    logs_dir: root.join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                shell,
            )
            .expect("spawn");
        let mut published = HashMap::new();
        let sampled = |registry: &Registry, path: &str| {
            registry
                .get("shell")
                .and_then(|session| session.view().terminal_cwd)
                .as_deref()
                == Some(path)
        };
        let root_text = root.to_string_lossy().into_owned();
        assert!(
            (0..500).any(|_| sampled(&registry, &root_text) || {
                std::thread::sleep(std::time::Duration::from_millis(20));
                false
            }),
            "the shell's directory was never sampled"
        );
        registry.changed_since(&mut published);
        registry.persist_now().expect("persist");

        registry
            .get("shell")
            .expect("session")
            .write_input(b"cd sub\r")
            .expect("cd");
        let sub = root.join("sub").to_string_lossy().into_owned();
        assert!(
            (0..500).any(|_| sampled(&registry, &sub) || {
                std::thread::sleep(std::time::Duration::from_millis(20));
                false
            }),
            "cd was never followed"
        );
        registry.changed_since(&mut published);
        assert!(registry.dirty, "a cd must schedule a write");
        registry.persist_now().expect("persist");
        let saved: serde_json::Value =
            serde_json::from_slice(&std::fs::read(root.join("state.json")).expect("state"))
                .expect("state JSON");
        assert_eq!(saved["sessions"][0]["terminalCwd"], sub.as_str());
        assert_eq!(saved["sessions"][0]["title"], "Build server");
        let _ = registry.terminate("shell", std::time::Duration::from_secs(2));
    }
}

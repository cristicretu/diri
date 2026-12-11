//! Takes in what Diri 2 leaves behind; the files are described in
//! [`diri_proto::hand_back`].
//!
//! Runs once at boot, before anything is served. The ledger is written last,
//! so whatever stops it halfway (a crash, a full disk) is simply done again by
//! the next Engine: ids are stable and every step finds its own earlier work.
//! Nothing here deletes a record or changes a running one.

use std::collections::HashMap;
use std::io::{self, Write};
use std::path::Path;
use std::time::SystemTime;

use diri_proto::hand_back::{HandBack, HandedSession, LEDGER_FILE_NAME, Ledger, VERSION};
use diri_proto::{
    AgentKind, DateMillis, ExitInfo, ExitReason, Resumability, SessionId, SessionStatus,
    TitleSource,
};

use crate::registry::{Registry, session_project_id};

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Taken {
    pub added: usize,
    pub updated: usize,
    pub skipped: usize,
    pub schedules: usize,
}

/// `Ok(None)` when there was nothing to do, or Diri 2 is still running.
pub fn take_in(registry: &mut Registry, dir: &Path, state_dir: &Path) -> io::Result<Option<Taken>> {
    if !dir.is_dir() || diri_proto::hand_back::successor_is_running(dir) {
        return Ok(None);
    }
    let found = diri_proto::hand_back::read(dir);
    let (off, written_at) = match &found {
        Ok(Some(found)) => (found.schedules_off.as_slice(), found.written_at),
        _ => (&[][..], 0.0),
    };
    // Apart from the sessions, and first: a Diri 2 that broke before it could
    // write anything still turned these off.
    let schedules = crate::control::reclaim_schedules(
        &state_dir.join(crate::layout_migration::SCHEDULES_STORE),
        off,
        written_at,
    )
    .map_err(|error| io::Error::other(error.message))?;
    let mut taken = Taken {
        schedules,
        ..Taken::default()
    };
    let Some(found) = found? else {
        return Ok((schedules > 0).then_some(taken));
    };
    let ledger = diri_proto::hand_back::read_ledger(state_dir)?;
    if ledger
        .as_ref()
        .is_some_and(|ledger| ledger.last_id == found.id)
    {
        return Ok((schedules > 0).then_some(taken));
    }
    let mut ledger = ledger.unwrap_or_else(|| Ledger {
        version: VERSION,
        last_id: String::new(),
        taken_at: DateMillis(0.0),
        sessions: Default::default(),
    });
    merge(registry, &found, &mut ledger, &mut taken);
    registry.persist_for_shutdown()?;
    ledger.last_id = found.id;
    ledger.taken_at = SystemTime::now().into();
    write_ledger(state_dir, &ledger)?;
    Ok(Some(taken))
}

/// Same rule as the session ids this Engine makes: they become file names.
fn safe_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
}

fn acceptable(registry: &Registry, session: &HandedSession) -> bool {
    let path = |path: &str| Path::new(path).is_absolute();
    safe_id(&session.id)
        && path(&session.cwd)
        && session.project.as_deref().is_none_or(path)
        && session
            .conversation
            .as_deref()
            .is_none_or(|id| !id.is_empty() && !id.starts_with('-') && id.len() <= 512)
        && (session.kind == AgentKind::SHELL.id() || registry.knows_agent(&session.kind))
}

fn merge(registry: &mut Registry, found: &HandBack, ledger: &mut Ledger, taken: &mut Taken) {
    let records = registry.records();
    let by_conversation: HashMap<(String, String), String> = records
        .iter()
        .filter(|record| record.host.is_none())
        .filter_map(|record| {
            let conversation = record.agent_session_id.clone()?;
            Some((
                (record.kind.id().to_owned(), conversation),
                record.id.0.clone(),
            ))
        })
        .collect();
    let mut placed: HashMap<&str, String> = HashMap::new();
    let mut added = Vec::new();
    for session in &found.sessions {
        if !acceptable(registry, session) {
            taken.skipped += 1;
            continue;
        }
        let existing = session
            .from
            .iter()
            .chain([&session.id])
            .find(|id| registry.has_record(id))
            .cloned()
            .or_else(|| {
                let conversation = session.conversation.clone()?;
                by_conversation
                    .get(&(session.kind.clone(), conversation))
                    .cloned()
            });
        let known = existing.clone().unwrap_or_else(|| session.id.clone());
        let before = ledger
            .sessions
            .insert(known.clone(), session.conversation.clone());
        ledger
            .sessions
            .insert(session.id.clone(), session.conversation.clone());
        if let Some(id) = existing {
            placed.insert(&session.id, id.clone());
            // A running one is right as it is, and a conversation already
            // handed back once may since have moved on here.
            let moved_on = session.conversation.is_some()
                && before.as_ref() != Some(&session.conversation)
                && !registry.is_live(&id);
            if moved_on && registry.carry_on(&id, session) {
                taken.updated += 1;
            }
            continue;
        }
        if before.is_some()
            || session
                .from
                .as_ref()
                .is_some_and(|from| ledger.sessions.contains_key(from))
        {
            taken.skipped += 1; // Deleted here after an earlier hand-back.
            continue;
        }
        registry.insert_record(new_record(session));
        registry.ensure_session_project(session.project.as_deref().unwrap_or(&session.cwd), None);
        placed.insert(&session.id, session.id.clone());
        added.push(session);
        taken.added += 1;
    }
    for session in added {
        let parent = session.parent.as_deref().and_then(|parent| {
            placed
                .get(parent)
                .cloned()
                .or_else(|| registry.has_record(parent).then(|| parent.to_owned()))
        });
        if let Some(parent) = parent.filter(|parent| *parent != session.id) {
            registry.set_parent(&session.id, SessionId(parent));
        }
    }
}

fn new_record(session: &HandedSession) -> diri_proto::SessionRecord {
    let mut record = crate::control::new_record(&session.id, &session.kind, &session.cwd);
    let root = session.project.as_deref().unwrap_or(&session.cwd);
    record.project_id = session_project_id(root, None);
    let title = session.title.trim();
    if !title.is_empty() {
        record.title = title.to_owned();
        record.title_source = if session.named {
            TitleSource::UserRename
        } else {
            TitleSource::AgentProvided
        };
    }
    record.agent_session_id = session.conversation.clone();
    // Not a process that ended here, so it is never counted as interrupted
    // and nothing resumes it unasked.
    record.status = SessionStatus::Exited(ExitInfo {
        reason: ExitReason::External,
        code: None,
        signal: None,
        system_restart: false,
        interrupted: false,
    });
    record.resumability = Resumability::Live;
    let now = record.created_at;
    let time = |at: f64| {
        if at > 0.0 && at <= now.0 {
            DateMillis(at)
        } else {
            now
        }
    };
    record.created_at = time(session.created_at);
    record.updated_at = time(session.updated_at);
    record.last_seen_at = Some(now);
    record.pinned = session.pinned;
    record.archived_at = session.archived.then_some(record.updated_at);
    record
}

fn write_ledger(state_dir: &Path, ledger: &Ledger) -> io::Result<()> {
    let path = state_dir.join(LEDGER_FILE_NAME);
    let temporary = path.with_extension("json.tmp");
    let _ = std::fs::remove_file(&temporary);
    let written = (|| {
        let mut file = diri_platform::security::create_private(&temporary)?;
        file.write_all(&serde_json::to_vec_pretty(ledger).map_err(io::Error::other)?)?;
        file.sync_all()?;
        std::fs::rename(&temporary, &path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::Arc;

    use rusqlite::Connection;
    use serde_json::{Value, json};

    const YEAR_2100: f64 = 4_102_444_800_000.0;

    struct Fixture {
        _root: tempfile::TempDir,
        dir: PathBuf,
        state: PathBuf,
    }

    impl Fixture {
        fn new() -> Self {
            let root = tempfile::tempdir().unwrap();
            let (dir, state) = (root.path().join("diri2"), root.path().join("state"));
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::create_dir_all(&state).unwrap();
            Self {
                _root: root,
                dir,
                state,
            }
        }

        fn registry(&self) -> Registry {
            let manifests = Path::new(env!("CARGO_MANIFEST_DIR")).join("manifests");
            let (engine, failed) =
                crate::detect::ManifestEngine::load_dir(&manifests).expect("manifests");
            assert!(failed.is_empty());
            let mut registry = Registry::new(Arc::new(engine), self.state.join("state.json"));
            registry.load().expect("state");
            registry
        }

        fn hand_back(&self, id: &str, sessions: Value, off: &[&str]) {
            let text = json!({
                "version": 1, "id": id, "writtenAt": 2_000.0,
                "sessions": sessions, "schedulesOff": off,
            });
            std::fs::write(
                self.dir.join(diri_proto::hand_back::FILE_NAME),
                text.to_string(),
            )
            .unwrap();
        }

        /// A whole Engine start, as far as this is concerned.
        fn boot(&self) -> (Registry, Option<Taken>) {
            let mut registry = self.registry();
            let taken = take_in(&mut registry, &self.dir, &self.state).expect("take in");
            (registry, taken)
        }
    }

    fn session(id: &str, conversation: &str) -> Value {
        json!({
            "id": id, "kind": "claude-code", "cwd": "/work/app", "title": "Fix the tests",
            "conversation": conversation, "createdAt": 1_000.0, "updatedAt": 1_500.0,
        })
    }

    fn own_record(registry: &mut Registry, id: &str, conversation: &str) {
        let mut record = crate::control::new_record(id, "claude-code", "/work/app");
        record.title = "Mine".into();
        record.agent_session_id = Some(conversation.into());
        record.transcript_path = Some("/work/old.jsonl".into());
        record.pinned = true;
        record.status = SessionStatus::Exited(ExitInfo {
            reason: ExitReason::DaemonRestart,
            code: None,
            signal: None,
            system_restart: false,
            interrupted: false,
        });
        registry.insert_record(record);
    }

    #[test]
    fn sessions_started_in_diri_2_can_be_resumed_here() {
        let fixture = Fixture::new();
        let mut child = session("odin-child", "c-2");
        child["parent"] = json!("odin-one");
        child["kind"] = json!("codex");
        child["cwd"] = json!("/work/app/.worktrees/x");
        child["project"] = json!("/work/app");
        child["archived"] = json!(true);
        child["named"] = json!(true);
        // Listed before its parent, and next to rows that must be refused.
        let mut unknown = session("odin-unknown", "c-3");
        unknown["kind"] = json!("not-an-agent");
        let mut escape = session("../escape", "c-4");
        escape["cwd"] = json!("/work");
        let option = session("odin-option", "--dangerous");
        fixture.hand_back(
            "a",
            json!([child, session("odin-one", "c-1"), unknown, escape, option]),
            &[],
        );
        let (registry, taken) = fixture.boot();
        let taken = taken.unwrap();
        assert_eq!((taken.added, taken.skipped), (2, 3));

        let one = registry.record("odin-one").unwrap();
        assert_eq!(one.title, "Fix the tests");
        assert_eq!(one.agent_session_id.as_deref(), Some("c-1"));
        assert!(one.can_resume(), "{:?}", one.resumability);
        assert_eq!(one.updated_at.0, 1_500.0);
        let child = registry.record("odin-child").unwrap();
        assert_eq!(child.parent.as_ref().unwrap().0, "odin-one");
        assert_eq!(child.title_source, TitleSource::UserRename);
        assert!(child.is_archived());
        assert_eq!(
            child.project_id, one.project_id,
            "the project, not the worktree"
        );
    }

    #[test]
    fn a_session_diri_2_carried_on_keeps_its_row_and_gets_the_newer_conversation() {
        let fixture = Fixture::new();
        let mut registry = fixture.registry();
        own_record(&mut registry, "s_one", "old");
        own_record(&mut registry, "s_two", "same");
        own_record(&mut registry, "s_three", "untouched");
        registry.persist_for_shutdown().unwrap();
        let untouched = registry.record("s_three").unwrap();

        let mut one = session("odin-d1", "newer");
        one["from"] = json!("s_one");
        // A chat that opened one of these conversations is that session too.
        fixture.hand_back("a", json!([one, session("odin-chat", "same")]), &[]);
        let (registry, taken) = fixture.boot();
        assert_eq!(taken.unwrap().added, 0);
        assert_eq!(registry.record_count(), 3, "no second row");
        let one = registry.record("s_one").unwrap();
        assert_eq!(one.agent_session_id.as_deref(), Some("newer"));
        assert_eq!(one.transcript_path, None);
        assert_eq!((one.title.as_str(), one.pinned), ("Mine", true));
        assert_eq!(registry.record("s_three").unwrap(), untouched);
    }

    #[test]
    fn a_second_return_neither_repeats_nor_undoes_anything() {
        let fixture = Fixture::new();
        let rows = || json!([session("odin-one", "c-1"), session("odin-two", "c-2")]);
        fixture.hand_back("a", rows(), &[]);
        let (mut registry, _) = fixture.boot();
        assert_eq!(fixture.boot().1, None, "the same file is taken once");

        // Here one moves on to another conversation and the other is deleted.
        registry.update_record("odin-one", |record| {
            record.agent_session_id = Some("c-9".into());
        });
        registry.remove("odin-two", &fixture.state).unwrap();
        registry.persist_for_shutdown().unwrap();

        fixture.hand_back("b", rows(), &[]);
        let (registry, taken) = fixture.boot();
        assert_eq!(taken.unwrap().added, 0);
        assert!(registry.record("odin-two").is_none(), "stays deleted");
        let one = registry.record("odin-one").unwrap();
        assert_eq!(
            one.agent_session_id.as_deref(),
            Some("c-9"),
            "Diri 2 knew less"
        );

        // Diri 2 carried it on after all.
        let mut newer = session("odin-one", "c-10");
        newer["updatedAt"] = json!(3_000.0);
        fixture.hand_back("c", json!([newer]), &[]);
        let (registry, _) = fixture.boot();
        assert_eq!(registry.record_count(), 1);
        let one = registry.record("odin-one").unwrap();
        assert_eq!(one.agent_session_id.as_deref(), Some("c-10"));
    }

    #[test]
    fn a_write_that_fails_is_done_again_at_the_next_start() {
        let fixture = Fixture::new();
        fixture.hand_back("a", json!([session("odin-one", "c-1")]), &[]);
        let mut registry = fixture.registry();
        registry.fail_next_persist = true;
        assert!(take_in(&mut registry, &fixture.dir, &fixture.state).is_err());
        assert!(!fixture.state.join(LEDGER_FILE_NAME).exists());

        // The records reached the disk this time, the ledger did not.
        std::fs::create_dir(fixture.state.join("diri2-hand-back.json.tmp")).unwrap();
        let mut registry = fixture.registry();
        assert!(take_in(&mut registry, &fixture.dir, &fixture.state).is_err());
        assert_eq!(fixture.registry().record_count(), 1);
        std::fs::remove_dir(fixture.state.join("diri2-hand-back.json.tmp")).unwrap();

        let (registry, taken) = fixture.boot();
        assert!(taken.is_some());
        assert_eq!(registry.record_count(), 1);
        assert_eq!(fixture.boot().1, None);
    }

    #[test]
    fn only_the_schedules_diri_2_turned_off_come_back_on() {
        let fixture = Fixture::new();
        let path = fixture.state.join(crate::layout_migration::SCHEDULES_STORE);
        assert_eq!(
            crate::control::reclaim_schedules(&path, &[], 0.0).unwrap(),
            0
        );
        assert!(!path.exists(), "never created for this");
        let db = Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE schedules_v1 (id TEXT PRIMARY KEY, record TEXT NOT NULL)")
            .unwrap();
        let put = |id: &str, enabled: bool, taken: Option<f64>, when: Value| {
            let mut record = json!({
                "id": id, "title": id, "enabled": enabled, "when": when,
                "spawn": { "kind": "claude-code", "cwd": "/work", "initialPrompt": "go" },
                "createdAt": 1.0, "revision": 4, "fromLater": { "kept": true },
            });
            if let Some(at) = taken {
                record["takenByDiriOdin"] = json!(at);
            }
            db.execute(
                "INSERT OR REPLACE INTO schedules_v1 VALUES (?1, ?2)",
                [id, &record.to_string()],
            )
            .unwrap();
        };
        let cron = || json!({ "kind": "cron", "expr": "0 9 * * *" });
        let once = |at: f64| json!({ "kind": "once", "at": at });
        put("taken", false, Some(1_000.0), cron());
        put("mine-off", false, None, cron());
        put("mine-on", true, None, cron());
        put("off-there", false, Some(1_000.0), cron());
        put("taken-later", false, Some(9_000.0), cron());
        put("past", false, Some(1_000.0), once(5.0));
        put("ahead", false, Some(1_000.0), once(YEAR_2100));
        // No sessions at all: a Diri 2 that only ever got this far.
        fixture.hand_back("a", json!([]), &["off-there", "taken-later"]);
        assert_eq!(fixture.boot().1.unwrap().schedules, 3);

        let get = |id: &str| -> Value {
            let raw: String = db
                .query_row("SELECT record FROM schedules_v1 WHERE id=?1", [id], |row| {
                    row.get(0)
                })
                .unwrap();
            serde_json::from_str(&raw).unwrap()
        };
        for (id, on) in [
            ("taken", true),
            ("mine-off", false),
            ("mine-on", true),
            ("off-there", false),
            ("taken-later", true),
            ("past", false),
            ("ahead", true),
        ] {
            let record = get(id);
            assert_eq!(record["enabled"], on, "{id}");
            assert!(record.get("takenByDiriOdin").is_none(), "{id}");
            assert_eq!(record["fromLater"]["kept"], true, "{id}");
            assert_eq!(record["revision"], 4, "{id}");
        }
        let now = DateMillis::from(SystemTime::now()).0;
        assert!(get("taken")["nextDue"].as_f64().unwrap() > now);
        assert_eq!(get("ahead")["nextDue"], YEAR_2100);

        // Without any hand-back: Diri 2 never opened properly.
        std::fs::remove_file(fixture.dir.join(diri_proto::hand_back::FILE_NAME)).unwrap();
        put("taken", false, Some(9_000.0), cron());
        assert_eq!(fixture.boot().1.unwrap().schedules, 1);
        assert_eq!(get("taken")["enabled"], true);
    }

    #[cfg(unix)]
    #[test]
    fn nothing_is_taken_while_diri_2_runs() {
        let fixture = Fixture::new();
        fixture.hand_back("a", json!([session("odin-one", "c-1")]), &[]);
        let listener =
            std::os::unix::net::UnixListener::bind(fixture.dir.join("daemon.sock")).unwrap();
        assert_eq!(fixture.boot().1, None);
        drop(listener);
        assert_eq!(fixture.boot().1.unwrap().added, 1);
    }
}

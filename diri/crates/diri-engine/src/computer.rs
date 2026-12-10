//! Computer use behind `computer.act`: every Agent drives Mac apps through
//! one shared, lazily-launched Cua Driver.
//!
//! The Engine owns a single `cua-driver mcp` child (stdio JSON-RPC), a proxy
//! to the driver daemon it also starts (see `setup`), which runs under
//! Diri's own Accessibility and Screen Recording grants, so ten Agents cost
//! one pipe, not ten processes. Each Diri session gets its own named Cua session: its
//! own agent cursor, badged with the tab's name. Apps are leased per process:
//! a session that acts on a pid holds it until it goes quiet, so two Agents
//! never type into the same window. The child is recycled after a quiet
//! spell; the daemon's own sessions expire on their own.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use diri_proto::ComputerForeground;
use serde_json::{Map, Value, json};

mod setup;
mod skills;
pub use setup::{Download, TESTED_VERSION};
pub use skills::{SKILL_CONFIRM, SKILL_INVALID, SKILL_NEEDS_SESSION, SKILL_NOT_FOUND};

/// No calls for this long → close the driver pipe. Matches the daemon's own
/// session expiry, so cursors and the pipe go away together.
const IDLE_TIMEOUT: Duration = Duration::from_secs(300);
/// One action's patience: `run_steps`/`run_script` batch several actions.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(120);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);
/// A lease outlives its last use by this long, so an Agent that pauses to
/// think keeps its app; then any other session may take it.
/// How long a confirmed grant is trusted before it is read again. Someone
/// switching a grant off mid-session gets the driver's own errors meanwhile.
const GRANTS_FRESH: Duration = Duration::from_secs(60);
/// How often one session may ask the app to offer setup.
/// A refused permission check restarts the daemon at most this often.
const REASK_INTERVAL: Duration = Duration::from_secs(10);
const NUDGE_INTERVAL: Duration = Duration::from_secs(600);
const LEASE_IDLE: Duration = Duration::from_secs(90);
/// Long edge of screenshots when the Agent does not ask for a size: what
/// vision models read at full fidelity, and well inside a control frame.
const DEFAULT_IMAGE_DIMENSION: u64 = 1568;
const MAX_IMAGE_DIMENSION: u64 = 2560;
/// Results are relayed on the control socket, one line of at most
/// `MAX_CONTROL_LINE_BYTES`; leave room for the envelope.
const MAX_RESULT_BYTES: usize = diri_proto::control::MAX_CONTROL_LINE_BYTES - 64 * 1024;
/// The driver runs background element and keyboard actions on different apps
/// in parallel, but every pixel, foreground and desktop action still goes
/// through one queue, so one long batch of those would hold up every other
/// Agent. Batches stay short enough to interleave.
const MAX_BATCH_STEPS: usize = 20;
/// How long a foreground action waits for the person to answer the Ask
/// prompt before it is refused.
const FOREGROUND_ASK_TIMEOUT: Duration = Duration::from_secs(60);
/// Cua caps badge labels at 28 characters.
const MAX_LABEL_CHARS: usize = 28;
/// The driver binds a session name to the pipe that first used it and never
/// lets another pipe reuse it, even after it ends, so every pipe gets fresh
/// names: the visible badge plus a tag of zero-width characters that renders
/// as nothing.
const NAME_TAG: [char; 4] = ['\u{200B}', '\u{200C}', '\u{200D}', '\u{2060}'];
const NAME_TAG_LEN: usize = 4;
const NAME_ATTEMPTS: u64 = 4;
/// Each session's cursor glides quickly and does not linger. Measured on
/// Cua Driver 0.36: an action costs ~1.27 s with the default motion and
/// ~0.8 s with this one; 0.38.1 brings a click to ~0.6 s. Ten sessions on
/// ten apps reach ~12 element clicks or text entries per second together
/// through the one MCP pipe, which answers calls as they finish.
const CURSOR_GLIDE_MS: u64 = 100;

/// Driver tools Diri does not hand to Agents: Diri owns each session's
/// lifecycle and cursor, and driver-wide configuration is the person's.
const HIDDEN_TOOLS: &[&str] = &[
    "start_session",
    "end_session",
    "escalate_session",
    "get_session_state",
    "set_agent_cursor_enabled",
    "set_agent_cursor_theme",
    "set_agent_cursor_motion",
    "set_config",
    "check_for_update",
    "install_extension",
    "install_ffmpeg",
    "replay_trajectory",
    "page",
    // A script's calls can't be checked against the background rule before
    // it runs; run_steps batches the same actions as data.
    "run_script",
];

/// Tools whose only job is to take the person's focus and keep it. Refused
/// whatever the foreground setting: the setting covers only the brief
/// foreground rung, which gives focus back.
const FOCUS_TOOLS: &[&str] = &["bring_to_front", "activate_app"];

/// Tools whose background route can still lend the target key focus for a
/// moment: a pixel click makes the target window key without raising it, and
/// a keystroke the person types in that instant lands in the target.
const POINTER_TOOLS: &[&str] = &["click", "double_click", "right_click", "drag"];
/// How long the person's keyboard must have been quiet before a pointer
/// action goes ahead, and the longest an action waits for that.
const TYPING_QUIET: Duration = Duration::from_millis(400);
const TYPING_WAIT_CAP: Duration = Duration::from_secs(10);

/// Tools that only look. Everything else may change an app, so a `pid` it
/// names must be leased to the caller.
const READ_ONLY_TOOLS: &[&str] = &[
    "check_permissions",
    "get_accessibility_tree",
    "get_agent_cursor_state",
    "get_browser_state",
    "get_config",
    "get_cursor_position",
    "get_desktop_state",
    "get_recording_state",
    "get_screen_size",
    "get_session",
    "get_window_state",
    "health_report",
    "list_apps",
    "list_displays",
    "list_sessions",
    "list_surfaces",
    "list_windows",
    "parse_visual_regions",
    "verify_state",
    "wait",
    "zoom",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComputerError {
    pub code: &'static str,
    pub message: String,
}

impl ComputerError {
    fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    fn driver(message: impl Into<String>) -> Self {
        Self::new(DRIVER_ERROR, message)
    }
}

/// The driver is not installed: a fact about this Mac, retrying cannot help.
pub const UNAVAILABLE: &str = "computer_unavailable";
/// Installed, but macOS has not allowed it yet. Only the person can fix it.
pub const PERMISSIONS: &str = "computer_permissions";
/// Another session is driving that app right now.
pub const APP_BUSY: &str = "computer_app_busy";
/// The tool is unknown or not offered to Agents.
pub const UNKNOWN_TOOL: &str = "computer_unknown_tool";
/// A `run_steps` batch longer than other Agents should wait for.
pub const BATCH_TOO_LONG: &str = "computer_batch_too_long";
/// The call would take the person's focus, keyboard or pointer: persistent
/// focus or desktop scope, which Diri never allows, or the brief foreground
/// rung when the person has not allowed it for this session.
pub const FOREGROUND_DENIED: &str = "computer_foreground_denied";
/// The driver process failed, timed out, or answered out of protocol.
pub const DRIVER_ERROR: &str = "computer_driver";

/// Who is calling: the Diri session, and the words for its cursor badge.
pub struct Caller<'a> {
    pub session_id: &'a str,
    pub badge: &'a str,
}

#[derive(Clone)]
pub struct ComputerUse {
    shared: Arc<Shared>,
}

struct Shared {
    inner: Mutex<Inner>,
    /// Waiting requests, apart from `inner`: the reader delivers replies
    /// while a launch holds `inner` through its handshake.
    pending: Mutex<HashMap<u64, Waiter>>,
    /// The live launch, readable without `inner` (see `read_replies`).
    incarnation: AtomicU64,
    binary: Option<PathBuf>,
    /// Where setup keeps downloaded drivers, one directory per version.
    root: PathBuf,
    /// Diri's daemon socket.
    socket: PathBuf,
    download: Download,
    setup: Mutex<setup::SetupState>,
    /// Who may use the foreground rung. Apart from `inner`: a call waiting
    /// for the person's answer must not hold up the driver.
    foreground: Mutex<Foreground>,
    foreground_answered: Condvar,
    /// Where foreground prompts and grant changes are published.
    events: OnceLock<crate::events::EventBus>,
    /// Which life of an open session is running now; see [`Life`].
    life: OnceLock<Box<Life>>,
    /// Learned app tasks, under `root/app-skills`.
    skills: skills::AppSkills,
}

/// The current life of an open session: an opaque key that changes when its
/// Agent process ends (exit then resume, or the Agent quitting back to its
/// login shell), or `None` once the session is closed, archived or gone.
/// Foreground grants are held per life, so they end with the Agent the person
/// answered for. Looked up while the foreground lock is held: implementations
/// may take the Registry lock, so no caller may hold the Registry while
/// taking the foreground lock.
pub type Life = dyn Fn(&str) -> Option<String> + Send + Sync;
/// A [`Life`] lookup borrowed for one bookkeeping step.
type LifeOf<'a> = &'a dyn Fn(&str) -> Option<String>;

type Waiter = mpsc::Sender<Result<Value, String>>;

#[derive(Default)]
struct Inner {
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    next_id: u64,
    incarnation: u64,
    last_activity: Option<Instant>,
    idle_sweeper_running: bool,
    /// The driver's `tools/list`, fetched once per launch.
    catalog: Option<Vec<Value>>,
    /// The driver daemon Diri started; stopped again when idle.
    daemon: Option<Child>,
    /// When the driver last confirmed both grants.
    granted_at: Option<Instant>,
    /// When a refused check last restarted the daemon to re-ask macOS.
    reasked_at: Option<Instant>,
    /// When each session last asked the app to offer setup.
    nudged: HashMap<String, Instant>,
    state: Sessions,
}

/// Which badge each Diri session drives under, and who holds which app.
/// Pure bookkeeping, kept apart from the pipe so it can be tested directly.
#[derive(Default, Debug)]
struct Sessions {
    labels: HashMap<String, String>,
    /// Each session's driver session name on the current pipe: its badge
    /// plus an invisible tag.
    driver_names: HashMap<String, String>,
    leases: HashMap<i64, Lease>,
}

#[derive(Debug, Clone)]
struct Lease {
    session_id: String,
    label: String,
    touched: Instant,
}

impl Sessions {
    /// The caller's badge label: stable for the session's life, unique among
    /// the badges this Engine has handed out.
    fn label_for(&mut self, caller: &Caller<'_>) -> String {
        if let Some(label) = self.labels.get(caller.session_id) {
            return label.clone();
        }
        let budget = MAX_LABEL_CHARS - NAME_TAG_LEN;
        let base = truncate_label(caller.badge.trim(), budget);
        let base = if base.is_empty() {
            "Diri agent".to_owned()
        } else {
            base
        };
        let taken = |candidate: &str| self.labels.values().any(|label| label == candidate);
        let mut label = base.clone();
        let mut n = 2;
        while taken(&label) {
            let suffix = format!(" {n}");
            label = format!(
                "{}{suffix}",
                truncate_label(&base, budget - suffix.chars().count())
            );
            n += 1;
        }
        self.labels
            .insert(caller.session_id.to_owned(), label.clone());
        label
    }

    /// Checks (and on success takes or renews) the caller's lease on every
    /// pid. `is_live` says whether a holder session still exists; a dead or
    /// quiet holder loses its lease to the caller.
    fn lease(
        &mut self,
        session_id: &str,
        label: &str,
        pids: &[i64],
        now: Instant,
        is_live: &dyn Fn(&str) -> bool,
    ) -> Result<(), ComputerError> {
        for pid in pids {
            if let Some(lease) = self.leases.get(pid)
                && lease.session_id != session_id
                && now.saturating_duration_since(lease.touched) < LEASE_IDLE
                && is_live(&lease.session_id)
            {
                let wait = LEASE_IDLE.saturating_sub(now.saturating_duration_since(lease.touched));
                return Err(ComputerError::new(
                    APP_BUSY,
                    format!(
                        "pid {pid} is being driven by \"{}\" (free in at most {}s if it stops). \
                         Launch your own copy instead: launch_app with \
                         creates_new_application_instance:true returns a fresh pid and window.",
                        lease.label,
                        wait.as_secs().max(1)
                    ),
                ));
            }
        }
        for pid in pids {
            self.leases.insert(
                *pid,
                Lease {
                    session_id: session_id.to_owned(),
                    label: label.to_owned(),
                    touched: now,
                },
            );
        }
        Ok(())
    }

    /// Restarts the clock on the caller's own leases among `pids`.
    fn renew(&mut self, session_id: &str, pids: &[i64], now: Instant) {
        for pid in pids {
            if let Some(lease) = self.leases.get_mut(pid)
                && lease.session_id == session_id
            {
                lease.touched = now;
            }
        }
    }

    /// Gives back what a refused call took: it never acted on those apps.
    fn release(&mut self, session_id: &str, pids: &[i64]) {
        self.leases
            .retain(|pid, lease| lease.session_id != session_id || !pids.contains(pid));
    }

    fn forget_session(&mut self, session_id: &str) {
        self.labels.remove(session_id);
        self.driver_names.remove(session_id);
        self.leases
            .retain(|_, lease| lease.session_id != session_id);
    }
}

/// A session's answer about the foreground rung, kept for its life.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Grant {
    Allowed,
    /// The person said no or revoked it: refused without asking again.
    Denied,
}

/// What [`Foreground::gate`] decides for one foreground action.
#[derive(Debug, PartialEq, Eq)]
enum Gate {
    Allow,
    /// Ask the person and wait for the answer.
    Ask,
    Refuse(String),
}

/// The foreground setting and each session's grant. Pure bookkeeping, kept
/// apart from the waiting so it can be tested directly.
#[derive(Debug)]
struct Foreground {
    policy: ComputerForeground,
    /// Each session's answer, with the life ([`Life`]) it was given for.
    grants: HashMap<String, (Grant, String)>,
    /// Sessions whose question is open, with the life that asked.
    asking: HashMap<String, String>,
    ask_timeout: Duration,
}

impl Default for Foreground {
    fn default() -> Self {
        Self {
            policy: ComputerForeground::Off,
            grants: HashMap::new(),
            asking: Default::default(),
            ask_timeout: FOREGROUND_ASK_TIMEOUT,
        }
    }
}

impl Foreground {
    /// Decides for `session_id` in its current `life`. Answers given to an
    /// earlier life must already be pruned.
    fn gate(&mut self, session_id: &str, life: &str) -> Gate {
        match (
            self.policy,
            self.grants.get(session_id).map(|(grant, _)| *grant),
        ) {
            (ComputerForeground::Off, _) => Gate::Refuse(FOREGROUND_OFF_MESSAGE.to_owned()),
            (_, Some(Grant::Denied)) => Gate::Refuse(FOREGROUND_REFUSED_MESSAGE.to_owned()),
            (_, Some(Grant::Allowed)) => Gate::Allow,
            (ComputerForeground::Always, None) => {
                // Recorded, so the app marks the session and it can be revoked.
                self.grants
                    .insert(session_id.to_owned(), (Grant::Allowed, life.to_owned()));
                Gate::Allow
            }
            (ComputerForeground::Ask, None) => Gate::Ask,
        }
    }

    /// A stricter setting takes back what the looser one gave; Off forgets
    /// every answer, so turning it on again starts fresh. Re-saving the same
    /// setting changes nothing. Open questions close when the setting moves:
    /// their callers re-check the new one.
    fn configure(&mut self, policy: ComputerForeground) {
        if policy == self.policy {
            return;
        }
        if policy == ComputerForeground::Off {
            self.grants.clear();
        } else if policy.rank() < self.policy.rank() {
            self.grants.retain(|_, (grant, _)| *grant == Grant::Denied);
        }
        self.policy = policy;
        self.asking.clear();
    }

    /// The person's answer to an open question. False when nothing was
    /// asked (answered twice, or the caller gave up waiting).
    fn answer(&mut self, session_id: &str, allow: bool) -> bool {
        let Some(life) = self.asking.remove(session_id) else {
            return false;
        };
        let grant = if allow { Grant::Allowed } else { Grant::Denied };
        self.grants.insert(session_id.to_owned(), (grant, life));
        true
    }

    /// Takes foreground back from one session, or from every session that
    /// holds it. A revoked session is not asked again in this life.
    fn revoke(&mut self, session_id: Option<&str>, life: LifeOf<'_>) {
        match session_id {
            Some(id) => {
                let asked = self.asking.remove(id);
                if let Some(life) = asked.or_else(|| life(id)) {
                    self.grants.insert(id.to_owned(), (Grant::Denied, life));
                }
            }
            None => {
                for (grant, _) in self.grants.values_mut() {
                    *grant = Grant::Denied;
                }
                for (id, life) in self.asking.drain() {
                    self.grants.insert(id, (Grant::Denied, life));
                }
            }
        }
    }

    /// Drops answers and questions of sessions that closed, or whose Agent
    /// ended since.
    fn prune(&mut self, life: LifeOf<'_>) {
        self.grants
            .retain(|id, (_, given)| life(id).as_deref() == Some(given.as_str()));
        self.asking
            .retain(|id, asked| life(id).as_deref() == Some(asked.as_str()));
    }

    /// The sessions that may use the foreground rung now.
    fn allowed(&self) -> Vec<String> {
        if self.policy == ComputerForeground::Off {
            return Vec::new();
        }
        let mut ids: Vec<String> = self
            .grants
            .iter()
            .filter(|(_, (grant, _))| *grant == Grant::Allowed)
            .map(|(id, _)| id.clone())
            .collect();
        ids.sort();
        ids
    }
}

const FOREGROUND_OFF_MESSAGE: &str = "delivery_mode \"foreground\" briefly takes the person's \
     focus, and foreground actions are off. Use the background route: an element_token from \
     get_window_state, or pixel x,y with pid and window_id. If it can't reach the control (a \
     file picker, a system dialog, a sheet), stop and tell the person: they can do that step \
     themselves, or allow foreground actions in Diri Settings › Agents › Computer use › \
     Foreground actions and ask you to retry.";
const FOREGROUND_ENDED_MESSAGE: &str = "This session was closed or its Agent ended while \
     waiting to be allowed foreground actions.";
const FOREGROUND_REFUSED_MESSAGE: &str = "The person did not allow foreground actions for this \
     session (they said no or revoked it). Use the background route, or stop and tell the person \
     what you need them to do.";

impl ComputerUse {
    pub fn new() -> Self {
        let home = diri_platform::home_dir().unwrap_or_else(std::env::temp_dir);
        let mut socket =
            diri_proto::paths::DirijorPaths::runtime_dir(&home).join("cua-driver.sock");
        // Unix socket paths are capped at 104 bytes; a long home misses it.
        if socket.as_os_str().len() > 100 {
            socket = std::env::temp_dir().join("diri-cua-driver.sock");
        }
        Self::with_paths(
            None,
            diri_proto::paths::DirijorPaths::app_support(&home).join("computer-use"),
            socket,
            Download::default(),
        )
    }

    /// Tests point this at a fake driver.
    pub fn with_binary(binary: Option<PathBuf>) -> Self {
        let root = std::env::temp_dir().join("diri-computer-use-unused");
        let socket = root.join("cua-driver.sock");
        Self::with_paths(binary, root, socket, Download::default())
    }

    /// Tests: a fake driver, where setup downloads to, and from where.
    pub fn with_paths(
        binary: Option<PathBuf>,
        root: PathBuf,
        socket: PathBuf,
        download: Download,
    ) -> Self {
        Self {
            shared: Arc::new(Shared {
                inner: Mutex::new(Inner::default()),
                pending: Mutex::new(HashMap::new()),
                incarnation: AtomicU64::new(0),
                binary,
                root: root.clone(),
                socket,
                download,
                setup: Mutex::new(setup::SetupState::default()),
                foreground: Mutex::new(Foreground::default()),
                foreground_answered: Condvar::new(),
                events: OnceLock::new(),
                life: OnceLock::new(),
                skills: skills::AppSkills::new(root.join("app-skills")),
            }),
        }
    }

    fn binary(&self) -> Option<PathBuf> {
        self.shared.locate()
    }

    pub fn unavailable_reason(&self) -> Option<String> {
        self.binary().is_none().then(|| {
            "Computer use isn't set up on this Mac yet. Ask the user to open Diri Settings \
             › Agents › Computer use and click Set up; it takes a few seconds. Don't try \
             to install anything yourself."
                .to_owned()
        })
    }

    /// Whether macOS lets the driver see and control apps. A confirmed yes
    /// is trusted for [`GRANTS_FRESH`]; a no is asked again every call, so
    /// the first call after setup goes through. Unknown counts as yes: the
    /// driver will say so itself.
    fn permitted(&self) -> bool {
        if self
            .lock()
            .granted_at
            .is_some_and(|at| at.elapsed() < GRANTS_FRESH)
        {
            return true;
        }
        self.start_daemon();
        let Some(binary) = self.binary() else {
            return true;
        };
        let mut granted = self.grants(&binary).is_none_or(|(ax, screen)| ax && screen);
        // macOS answers from what was true when the daemon launched: one
        // started before the person allowed Diri would refuse until idle.
        // A fresh daemon asks again, at most every `REASK_INTERVAL`.
        if !granted && !self.overridden() {
            let due = {
                let mut inner = self.lock();
                let due = inner
                    .reasked_at
                    .is_none_or(|at| at.elapsed() >= REASK_INTERVAL);
                if due {
                    inner.reasked_at = Some(Instant::now());
                }
                due
            };
            if due {
                self.stop_daemon();
                self.start_daemon();
                granted = self.grants(&binary).is_none_or(|(ax, screen)| ax && screen);
            }
        }
        self.lock().granted_at = granted.then(Instant::now);
        granted
    }

    /// One `computer` call from an Agent. `tool` names a driver tool, or
    /// `tools` for the catalog. `is_live` answers whether a session exists,
    /// so leases held by ended sessions are reclaimed.
    pub fn act(
        &self,
        caller: &Caller<'_>,
        tool: &str,
        args: Value,
        is_live: &dyn Fn(&str) -> bool,
    ) -> Result<Value, ComputerError> {
        // A session learning an App Skill has its actions written down;
        // every other call skips this with one atomic load.
        if !self.shared.skills.is_learning(caller.session_id) {
            return self.act_unrecorded(caller, tool, args, is_live);
        }
        let recorded = args.as_object().cloned().unwrap_or_default();
        let result = self.act_unrecorded(caller, tool, args, is_live);
        self.shared
            .skills
            .observe(caller.session_id, tool, &recorded, result.as_ref().ok());
        result
    }

    /// [`Self::act`] without learn-mode recording: App Skills replay here.
    fn act_unrecorded(
        &self,
        caller: &Caller<'_>,
        tool: &str,
        args: Value,
        is_live: &dyn Fn(&str) -> bool,
    ) -> Result<Value, ComputerError> {
        if let Some(reason) = self.unavailable_reason() {
            return Err(ComputerError::new(UNAVAILABLE, reason));
        }
        // A Diri release that pins a newer driver updates the one set up
        // before, without the person pressing Update.
        self.finish_update();
        if tool == "tools" {
            return self.catalog_summary(args.get("name").and_then(Value::as_str));
        }
        // A driver without its grants doesn't refuse; it answers with empty
        // trees and blank captures, which an Agent would misread.
        if !self.permitted() {
            return Err(ComputerError::new(PERMISSIONS, PERMISSIONS_MESSAGE));
        }
        if HIDDEN_TOOLS.contains(&tool) {
            return Err(ComputerError::new(
                UNKNOWN_TOOL,
                format!("{tool} is managed by Diri and not available to Agents"),
            ));
        }
        let mut args = match args {
            Value::Null => Map::new(),
            Value::Object(map) => map,
            _ => {
                return Err(ComputerError::new(
                    UNKNOWN_TOOL,
                    "args must be an object of the tool's arguments",
                ));
            }
        };
        if let Some(reason) = takes_focus(tool, &args) {
            return Err(ComputerError::new(FOREGROUND_DENIED, reason));
        }
        if tool == "run_steps"
            && let Some(steps) = args.get("steps").and_then(Value::as_array)
            && steps.len() > MAX_BATCH_STEPS
        {
            return Err(ComputerError::new(
                BATCH_TOO_LONG,
                format!(
                    "run_steps takes at most {MAX_BATCH_STEPS} steps per call ({} given): other \
                     agents share this Mac's driver and wait while a batch runs. Split it.",
                    steps.len()
                ),
            ));
        }
        // Relaunch a pipe that died before reading its catalog or names: a
        // name from the dead pipe is refused by the new one.
        self.start_daemon();
        {
            let mut inner = self.lock();
            self.ensure_running(&mut inner)
                .map_err(ComputerError::driver)?;
        }
        let catalog = self.catalog()?;
        if !catalog.iter().any(|entry| entry["name"] == tool) {
            return Err(ComputerError::new(
                UNKNOWN_TOOL,
                format!("no computer tool named {tool}; call tool \"tools\" for the list"),
            ));
        }

        let foreground = uses_foreground(tool, &args);
        if foreground {
            self.admit_foreground(caller)?;
        }

        let pids = mentioned_pids(&Value::Object(args.clone()));
        let (label, start) = {
            let mut inner = self.lock();
            let label = inner.state.label_for(caller);
            if !READ_ONLY_TOOLS.contains(&tool) {
                inner
                    .state
                    .lease(caller.session_id, &label, &pids, Instant::now(), is_live)?;
            }
            let name = inner.state.driver_names.get(caller.session_id).cloned();
            (label, name)
        };
        // Only once the call is going ahead: a refused call starts nothing.
        let name = match start {
            Some(name) => name,
            None => self.start_driver_session(caller.session_id, &label),
        };
        bound_screenshot(tool, &mut args);
        // The foreground rung fronts the target for a moment: a keystroke
        // the person types then would land there too.
        if !READ_ONLY_TOOLS.contains(&tool) && (foreground || moves_pointer(tool, &args)) {
            wait_for_typing_pause(keyboard_idle, std::thread::sleep);
        }

        let call = |name: &str| {
            let mut args = args.clone();
            args.insert("session".into(), Value::String(name.to_owned()));
            self.request(
                "tools/call",
                json!({"name": tool, "arguments": Value::Object(args)}),
                REQUEST_TIMEOUT,
            )
            .map_err(ComputerError::driver)
        };
        let mut result = call(&name)?;
        // The driver refuses before acting, so the retry cannot act twice.
        if session_gone(&result) {
            let name = self.revive_driver_session(caller.session_id, &label, &name);
            result = call(&name)?;
            if session_gone(&result) {
                self.lock().state.release(caller.session_id, &pids);
                return Err(ComputerError::driver(SESSION_LOST_MESSAGE));
            }
        }
        if needs_permission(&result) {
            self.lock().state.release(caller.session_id, &pids);
            return Err(ComputerError::new(PERMISSIONS, PERMISSIONS_MESSAGE));
        }

        {
            let mut inner = self.lock();
            // A lease counts from the end of its holder's last call, reads
            // included: a long batch or a careful look keeps the app.
            inner.state.renew(caller.session_id, &pids, Instant::now());
            // A launched app belongs to whoever launched it.
            if tool == "launch_app"
                && let Some(pid) = result["structuredContent"]["pid"].as_i64()
            {
                let _ =
                    inner
                        .state
                        .lease(caller.session_id, &label, &[pid], Instant::now(), &|_| {
                            false
                        });
            }
        }
        fit_result(result)
    }

    /// Starts the caller's driver session with Diri's quick cursor under a
    /// name no earlier pipe has used, and remembers it for this pipe. Best
    /// effort: a driver that refuses keeps its default motion and the call
    /// goes ahead under the last name tried.
    fn start_driver_session(&self, session_id: &str, label: &str) -> String {
        let hasher = std::collections::hash_map::RandomState::new();
        let seed = std::hash::BuildHasher::hash_one(&hasher, session_id);
        let mut name = String::new();
        for attempt in 0..NAME_ATTEMPTS {
            // Counted up from the random start, never drawn again: there are
            // only 256 tags, and a second draw can repeat the taken one.
            name = tagged(label, seed.wrapping_add(attempt));
            let reply = self.request(
                "tools/call",
                json!({"name": "start_session", "arguments": {
                    "session": name,
                    "cursor_motion": {"glide_duration_ms": CURSOR_GLIDE_MS, "dwell_after_click_ms": 0},
                }}),
                HANDSHAKE_TIMEOUT,
            );
            let taken = reply.as_ref().is_ok_and(|reply| {
                matches!(
                    reply["structuredContent"]["code"].as_str(),
                    Some("session_unavailable" | "session_ended")
                )
            });
            if !taken {
                break;
            }
        }
        self.lock()
            .state
            .driver_names
            .insert(session_id.to_owned(), name.clone());
        name
    }

    /// Replaces a driver session the driver has ended: ends it for good so
    /// its app locks go now rather than on expiry, then starts a fresh name.
    /// A concurrent call that already replaced it wins.
    fn revive_driver_session(&self, session_id: &str, label: &str, stale: &str) -> String {
        if let Some(current) = self.lock().state.driver_names.get(session_id)
            && current != stale
        {
            return current.clone();
        }
        let _ = self.request(
            "tools/call",
            json!({"name": "end_session", "arguments": {"session": stale}}),
            HANDSHAKE_TIMEOUT,
        );
        self.start_driver_session(session_id, label)
    }

    /// Whether to tell the app this session wants computer use set up: once
    /// per session per [`NUDGE_INTERVAL`], so a retrying Agent is one prompt.
    pub fn should_nudge(&self, session_id: &str) -> bool {
        let mut inner = self.lock();
        let now = Instant::now();
        let due = inner
            .nudged
            .get(session_id)
            .is_none_or(|at| now.duration_since(*at) >= NUDGE_INTERVAL);
        if due {
            inner.nudged.insert(session_id.to_owned(), now);
        }
        due
    }

    /// Lets go of a session's badge and leases (its tab closed).
    pub fn forget_session(&self, session_id: &str) {
        self.lock().state.forget_session(session_id);
    }

    /// Forgets a session's foreground answer (its tab closed). A call still
    /// waiting for the person's answer wakes and is refused.
    pub fn forget_foreground(&self, session_id: &str) {
        self.change_foreground(|foreground, _| {
            foreground.grants.remove(session_id);
            foreground.asking.remove(session_id);
        });
    }

    /// How the Engine tells which life of a session is running. Set once;
    /// without it (tests) every session is open and never ends.
    pub fn set_life(&self, life: Box<Life>) {
        let _ = self.shared.life.set(life);
    }

    fn life_of(&self, session_id: &str) -> Option<String> {
        match self.shared.life.get() {
            Some(life) => life(session_id),
            None => Some(String::new()),
        }
    }

    /// Where foreground prompts and grant changes are published. Set once.
    pub fn set_events(&self, events: crate::events::EventBus) {
        let _ = self.shared.events.set(events);
    }

    fn foreground(&self) -> std::sync::MutexGuard<'_, Foreground> {
        self.shared
            .foreground
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn foreground_policy(&self) -> ComputerForeground {
        self.foreground().policy
    }

    /// `computer.configure`.
    pub fn configure_foreground(&self, policy: ComputerForeground) {
        self.change_foreground(|foreground, _| foreground.configure(policy));
    }

    /// `computer.foreground_answer`. False when no question was open.
    pub fn answer_foreground(&self, session_id: &str, allow: bool) -> bool {
        let mut answered = false;
        self.change_foreground(|foreground, _| answered = foreground.answer(session_id, allow));
        answered
    }

    /// `computer.foreground_revoke`.
    pub fn revoke_foreground(&self, session_id: Option<&str>) {
        self.change_foreground(|foreground, life| foreground.revoke(session_id, life));
    }

    /// The sessions that may use the foreground rung, after dropping
    /// answers given to sessions or Agents that have ended.
    pub fn foreground_sessions(&self) -> Vec<String> {
        self.change_foreground(|foreground, life| foreground.prune(life));
        self.foreground().allowed()
    }

    /// Applies `change`, wakes callers waiting for an answer, and tells the
    /// app when the set of allowed sessions moved.
    fn change_foreground(&self, change: impl FnOnce(&mut Foreground, LifeOf<'_>)) {
        let life = |id: &str| self.life_of(id);
        let (before, after) = {
            let mut foreground = self.foreground();
            let before = foreground.allowed();
            change(&mut foreground, &life);
            (before, foreground.allowed())
        };
        self.shared.foreground_answered.notify_all();
        if before != after {
            self.publish_foreground(after);
        }
    }

    fn publish_foreground(&self, sessions: Vec<String>) {
        if let Some(events) = self.shared.events.get() {
            events.publish_encoded(
                diri_proto::EventName::COMPUTER_FOREGROUND_CHANGED,
                &diri_proto::ComputerForegroundChangedEvent {
                    sessions: sessions.into_iter().map(diri_proto::SessionId).collect(),
                },
                None,
            );
        }
    }

    /// Lets one foreground action through, or says why not. Under Ask, the
    /// session's first one waits for the person's answer. The wait ends
    /// early, refused, when the session closes or its Agent ends.
    fn admit_foreground(&self, caller: &Caller<'_>) -> Result<(), ComputerError> {
        let id = caller.session_id;
        let life_of = |id: &str| self.life_of(id);
        let mut deadline = None;
        let mut asked_in: Option<String> = None;
        let mut foreground = self.foreground();
        loop {
            let before = foreground.allowed();
            let open = foreground.asking.len();
            foreground.prune(&life_of);
            if foreground.asking.len() != open {
                // Someone else's question closed with its Agent: wake it.
                self.shared.foreground_answered.notify_all();
            }
            let life = life_of(id);
            let gate = match &life {
                None => Gate::Refuse(FOREGROUND_ENDED_MESSAGE.to_owned()),
                // The question was asked for an Agent that has since ended.
                Some(now) if asked_in.as_ref().is_some_and(|asked| asked != now) => {
                    Gate::Refuse(FOREGROUND_ENDED_MESSAGE.to_owned())
                }
                Some(now) => foreground.gate(id, now),
            };
            let after = foreground.allowed();
            match gate {
                Gate::Allow | Gate::Refuse(_) => {
                    drop(foreground);
                    if before != after {
                        self.publish_foreground(after);
                    }
                    return match gate {
                        Gate::Refuse(reason) => Err(ComputerError::new(FOREGROUND_DENIED, reason)),
                        _ => Ok(()),
                    };
                }
                Gate::Ask => {}
            }
            let life = life.expect("a closed session is refused above");
            asked_in = Some(life.clone());
            let timeout = foreground.ask_timeout;
            let deadline = *deadline.get_or_insert_with(|| Instant::now() + timeout);
            let remaining = deadline.saturating_duration_since(Instant::now());
            // Another call from this session may already have asked.
            if !foreground.asking.contains_key(id) {
                foreground.asking.insert(id.to_owned(), life);
                if let Some(events) = self.shared.events.get() {
                    events.publish_encoded(
                        diri_proto::EventName::COMPUTER_FOREGROUND_REQUESTED,
                        &diri_proto::ComputerForegroundRequestedEvent {
                            session_id: diri_proto::SessionId(id.to_owned()),
                            badge: caller.badge.to_owned(),
                            timeout_ms: remaining.as_millis() as u64,
                        },
                        Some(id),
                    );
                }
            }
            let (guard, waited) = self
                .shared
                .foreground_answered
                .wait_timeout_while(foreground, remaining, |foreground| {
                    foreground.asking.contains_key(id)
                })
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            foreground = guard;
            if waited.timed_out() && foreground.asking.remove(id).is_some() {
                return Err(ComputerError::new(
                    FOREGROUND_DENIED,
                    format!(
                        "The person did not answer the request to allow foreground actions \
                         within {}s. Tell them what you need and why, then retry once they \
                         are back.",
                        timeout.as_secs()
                    ),
                ));
            }
        }
    }

    #[cfg(all(test, unix))]
    fn set_foreground_ask_timeout(&self, timeout: Duration) {
        self.foreground().ask_timeout = timeout;
    }

    /// Closes the driver pipe and wakes every pending caller.
    pub fn shutdown(&self) {
        if let Ok(mut inner) = self.shared.inner.lock() {
            terminate(&self.shared, &mut inner, "computer use stopped");
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.shared
            .inner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn catalog(&self) -> Result<Vec<Value>, ComputerError> {
        if let Some(catalog) = self.lock().catalog.clone() {
            return Ok(catalog);
        }
        let listed = self
            .request("tools/list", json!({}), HANDSHAKE_TIMEOUT)
            .map_err(ComputerError::driver)?;
        let tools: Vec<Value> = listed["tools"]
            .as_array()
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter(|tool| {
                tool["name"]
                    .as_str()
                    .is_some_and(|name| !HIDDEN_TOOLS.contains(&name))
            })
            .collect();
        if tools.is_empty() {
            return Err(ComputerError::driver("Cua Driver listed no tools"));
        }
        self.lock().catalog = Some(tools.clone());
        Ok(tools)
    }

    /// `tools`: one line per tool, or one tool's full schema by `name`.
    fn catalog_summary(&self, name: Option<&str>) -> Result<Value, ComputerError> {
        let catalog = self.catalog()?;
        if let Some(name) = name {
            return catalog
                .into_iter()
                .find(|tool| tool["name"] == name)
                .map(|tool| {
                    json!({"name": tool["name"], "description": tool["description"],
                           "args": strip_session(tool["inputSchema"].clone())})
                })
                .ok_or_else(|| {
                    ComputerError::new(UNKNOWN_TOOL, format!("no computer tool named {name}"))
                });
        }
        let tools: Vec<Value> = catalog
            .iter()
            .map(|tool| {
                json!({"name": tool["name"],
                       "summary": first_sentence(tool["description"].as_str().unwrap_or(""))})
            })
            .collect();
        Ok(json!({"tools": tools,
                  "hint": "Pass {\"tool\":\"tools\",\"args\":{\"name\":\"<tool>\"}} for one tool's full arguments."}))
    }

    fn request(&self, method: &str, params: Value, timeout: Duration) -> Result<Value, String> {
        // Before the pipe: the proxy only connects; Diri owns the daemon.
        self.start_daemon();
        let (id, receiver) = {
            let mut inner = self.lock();
            self.ensure_running(&mut inner)?;
            send(&self.shared, &mut inner, method, params)?
        };
        await_reply(&self.shared, id, &receiver, timeout)
    }

    fn ensure_running(&self, inner: &mut Inner) -> Result<(), String> {
        inner.last_activity = Some(Instant::now());
        if let Some(child) = inner.child.as_mut() {
            if child.try_wait().ok().flatten().is_none() {
                return Ok(());
            }
            inner.child = None;
            inner.stdin = None;
            inner.catalog = None;
        }
        let binary = self.binary().ok_or("Cua Driver is not installed")?;
        let mut child = setup::quiet(Command::new(&binary).arg("mcp"))
            .args(self.socket_args())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|error| format!("failed to start {}: {error}", binary.display()))?;
        inner.stdin = child.stdin.take();
        let stdout = child.stdout.take().ok_or("driver has no stdout")?;
        inner.incarnation += 1;
        self.shared
            .incarnation
            .store(inner.incarnation, Ordering::Release);
        inner.catalog = None;
        // A new pipe is a new driver transport: its sessions start fresh, so
        // badges from the last one no longer exist there.
        inner.state.driver_names.clear();
        let incarnation = inner.incarnation;
        let shared = Arc::downgrade(&self.shared);
        std::thread::Builder::new()
            .name("diri-computer-driver".into())
            .spawn(move || read_replies(stdout, shared, incarnation))
            .map_err(|error| format!("failed to start driver reader: {error}"))?;
        inner.child = Some(child);

        // MCP handshake, under the lock: nothing else may reach the pipe
        // before the driver has been initialized.
        let (id, receiver) = send(
            &self.shared,
            inner,
            "initialize",
            json!({"protocolVersion": "2025-06-18", "capabilities": {},
                   "clientInfo": {"name": "diri", "version": env!("CARGO_PKG_VERSION")}}),
        )?;
        let reply = receiver.recv_timeout(HANDSHAKE_TIMEOUT);
        forget(&self.shared, id);
        match reply {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => {
                terminate(&self.shared, inner, "driver refused to initialize");
                return Err(format!("Cua Driver refused to initialize: {error}"));
            }
            Err(_) => {
                terminate(&self.shared, inner, "driver did not initialize");
                return Err("Cua Driver did not answer initialize".into());
            }
        }
        write_line(
            inner,
            &json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        )?;

        self.ensure_sweeper(inner);
        Ok(())
    }

    fn ensure_sweeper(&self, inner: &mut Inner) {
        if !inner.idle_sweeper_running {
            inner.idle_sweeper_running = true;
            let shared = Arc::downgrade(&self.shared);
            let _ = std::thread::Builder::new()
                .name("diri-computer-idle".into())
                .spawn(move || sweep_idle(shared));
        }
    }
}

impl Default for ComputerUse {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for Shared {
    fn drop(&mut self) {
        if let Ok(inner) = self.inner.get_mut() {
            inner.stdin = None;
            if let Some(mut child) = inner.child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            if let Some(mut daemon) = inner.daemon.take() {
                let _ = daemon.kill();
                let _ = daemon.wait();
            }
        }
    }
}

type Pending = (u64, mpsc::Receiver<Result<Value, String>>);

fn send(
    shared: &Shared,
    inner: &mut Inner,
    method: &str,
    params: Value,
) -> Result<Pending, String> {
    inner.next_id += 1;
    let id = inner.next_id;
    let (sender, receiver) = mpsc::channel();
    pending(shared).insert(id, sender);
    if let Err(error) = write_line(
        inner,
        &json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}),
    ) {
        forget(shared, id);
        return Err(error);
    }
    Ok((id, receiver))
}

fn pending(shared: &Shared) -> std::sync::MutexGuard<'_, HashMap<u64, Waiter>> {
    shared
        .pending
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn forget(shared: &Shared, id: u64) {
    pending(shared).remove(&id);
}

fn write_line(inner: &mut Inner, message: &Value) -> Result<(), String> {
    let stdin = inner.stdin.as_mut().ok_or("driver is not running")?;
    let mut line = serde_json::to_vec(message).map_err(|error| error.to_string())?;
    line.push(b'\n');
    stdin
        .write_all(&line)
        .and_then(|()| stdin.flush())
        .map_err(|error| format!("driver write failed: {error}"))
}

fn await_reply(
    shared: &Shared,
    id: u64,
    receiver: &mpsc::Receiver<Result<Value, String>>,
    timeout: Duration,
) -> Result<Value, String> {
    match receiver.recv_timeout(timeout) {
        Ok(result) => result,
        Err(_) => {
            forget(shared, id);
            Err(format!(
                "Cua Driver did not answer within {}s",
                timeout.as_secs()
            ))
        }
    }
}

/// Routes each reply line to its waiting request until the pipe closes.
fn read_replies(
    stdout: std::process::ChildStdout,
    shared: std::sync::Weak<Shared>,
    incarnation: u64,
) {
    for line in BufReader::new(stdout).lines() {
        let Ok(line) = line else { break };
        let Ok(message) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let Some(id) = message.get("id").and_then(Value::as_u64) else {
            // Notifications (progress, logs) need no answer.
            continue;
        };
        let Some(shared) = shared.upgrade() else {
            return;
        };
        // Ids are never reused across launches, so a stale reader cannot
        // answer its successor's requests.
        if let Some(sender) = pending(&shared).remove(&id) {
            let outcome = match message.get("error") {
                Some(error) => Err(error["message"]
                    .as_str()
                    .map_or_else(|| error.to_string(), str::to_owned)),
                None => Ok(message.get("result").cloned().unwrap_or(Value::Null)),
            };
            let _ = sender.send(outcome);
        }
    }
    let Some(shared) = shared.upgrade() else {
        return;
    };
    if shared.incarnation.load(Ordering::Acquire) != incarnation {
        return;
    }
    // Fail the waiters first: a launch may hold `inner` while it waits for
    // the handshake this exit will never answer.
    for (_, sender) in pending(&shared).drain() {
        let _ = sender.send(Err("Cua Driver exited".into()));
    }
    let Ok(mut inner) = shared.inner.lock() else {
        return;
    };
    if inner.incarnation == incarnation {
        terminate(&shared, &mut inner, "Cua Driver exited");
    }
}

fn sweep_idle(shared: std::sync::Weak<Shared>) {
    loop {
        std::thread::sleep(Duration::from_secs(30));
        let Some(shared) = shared.upgrade() else {
            return;
        };
        let Ok(mut inner) = shared.inner.lock() else {
            return;
        };
        let quiet = inner
            .last_activity
            .is_some_and(|at| at.elapsed() > IDLE_TIMEOUT);
        if quiet && pending(&shared).is_empty() && (inner.child.is_some() || inner.daemon.is_some())
        {
            terminate(&shared, &mut inner, "driver closed after idle timeout");
            inner.state = Sessions::default();
            inner.granted_at = None;
            if inner.daemon.is_some() {
                drop(inner);
                ComputerUse { shared }.stop_daemon();
            }
        }
    }
}

/// Closing stdin ends `cua-driver mcp` (and with it the transport's sessions
/// and cursors); a driver that ignores it is killed.
fn terminate(shared: &Shared, inner: &mut Inner, reason: &str) {
    inner.stdin = None;
    inner.catalog = None;
    for (_, sender) in pending(shared).drain() {
        let _ = sender.send(Err(reason.to_owned()));
    }
    let Some(mut child) = inner.child.take() else {
        return;
    };
    let deadline = Instant::now() + Duration::from_millis(500);
    while Instant::now() < deadline {
        if child.try_wait().ok().flatten().is_some() {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let _ = child.kill();
    let _ = child.wait();
}

const PERMISSIONS_MESSAGE: &str = "Computer use is installed, but macOS hasn't allowed it to see \
     and control apps yet. Ask the user to open Diri Settings › Agents › Computer use and \
     finish setup (two switches in System Settings). Don't change System Settings yourself.";

const SESSION_LOST_MESSAGE: &str = "Computer use lost this session's driver session and could \
     not restart it. Nothing was done. Retry the call; if it fails again, tell the user.";

/// The driver refused because the call's session has ended or never started.
fn session_gone(result: &Value) -> bool {
    if result["isError"] != true {
        return false;
    }
    if matches!(
        result["structuredContent"]["code"].as_str(),
        Some("session_ended" | "session_not_started")
    ) {
        return true;
    }
    result["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|block| block["text"].as_str())
        .any(|text| text.contains("session has ended") && text.contains("start_session"))
}

/// The driver refused because a macOS grant is missing.
fn needs_permission(result: &Value) -> bool {
    if result["isError"] != true {
        return false;
    }
    let code = result["structuredContent"]["code"].as_str().unwrap_or("");
    let text: String = result["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|block| block["text"].as_str())
        .collect();
    [
        "permissions_pending",
        "permission_denied",
        "missing_accessibility",
        "missing_screen_recording",
    ]
    .iter()
    .any(|needle| code == *needle || text.contains(needle))
}

/// Why a call would take the person's focus, keyboard or pointer and keep
/// it, if it would: desktop scope (the frontmost app, the real pointer), or a
/// tool that fronts a window and leaves it there. Refused whatever the
/// foreground setting. `run_steps` nests actions, so every level is checked.
/// Reads never take focus. The brief foreground rung is [`uses_foreground`].
fn takes_focus(tool: &str, args: &Map<String, Value>) -> Option<String> {
    fn walk(value: &Value) -> Option<&'static str> {
        match value {
            Value::Object(map) => {
                if map.get("scope").and_then(Value::as_str) == Some("desktop")
                    || map.get("kind").and_then(Value::as_str) == Some("desktop")
                {
                    return Some("desktop scope");
                }
                if let Some(name) = map.get("tool").and_then(Value::as_str)
                    && let Some(found) = FOCUS_TOOLS.iter().find(|focus| **focus == name)
                {
                    return Some(found);
                }
                if let Some(found) = FOCUS_TOOLS.iter().find(|focus| map.contains_key(**focus)) {
                    return Some(found);
                }
                map.values().find_map(walk)
            }
            Value::Array(items) => items.iter().find_map(walk),
            _ => None,
        }
    }
    if READ_ONLY_TOOLS.contains(&tool) {
        return None;
    }
    let what = FOCUS_TOOLS
        .iter()
        .find(|focus| **focus == tool)
        .copied()
        .or_else(|| walk(&Value::Object(args.clone())))?;
    Some(format!(
        "{what} would take the person's focus, keyboard or pointer and keep it, which Diri never \
         allows. Use the background route: an element_token from get_window_state, or pixel x,y \
         with pid and window_id. If the background route can't reach the control, retry that one \
         action with delivery_mode \"foreground\" (it gives focus back, and needs the person \
         to allow foreground actions), or stop and tell the person what you need them to do."
    ))
}

/// Whether a call asks for the brief foreground rung anywhere, batches
/// included: front the target, act, restore the prior app. Reads never do.
fn uses_foreground(tool: &str, args: &Map<String, Value>) -> bool {
    fn walk(value: &Value) -> bool {
        match value {
            Value::Object(map) => {
                map.get("delivery_mode").and_then(Value::as_str) == Some("foreground")
                    || map.values().any(walk)
            }
            Value::Array(items) => items.iter().any(walk),
            _ => false,
        }
    }
    !READ_ONLY_TOOLS.contains(&tool) && walk(&Value::Object(args.clone()))
}

/// Whether a call may take the pixel route that lends the target key focus
/// for a moment: a pointer tool, or pixel `x`,`y` anywhere (`type_text` and
/// `hotkey` pixel-click a field first), batches included.
fn moves_pointer(tool: &str, args: &Map<String, Value>) -> bool {
    fn walk(value: &Value) -> bool {
        match value {
            Value::Object(map) => {
                (map.contains_key("x") && map.contains_key("y"))
                    || map
                        .get("tool")
                        .and_then(Value::as_str)
                        .is_some_and(|name| POINTER_TOOLS.contains(&name))
                    || POINTER_TOOLS.iter().any(|name| map.contains_key(*name))
                    || map.values().any(walk)
            }
            Value::Array(items) => items.iter().any(walk),
            _ => false,
        }
    }
    POINTER_TOOLS.contains(&tool) || walk(&Value::Object(args.clone()))
}

/// Holds a pointer action until the person has stopped typing for
/// `TYPING_QUIET`, at most `TYPING_WAIT_CAP`, so the target's moment of key
/// focus never catches their keystrokes. Costs nothing while they aren't
/// typing; `idle` is `None` where the keyboard can't be read.
fn wait_for_typing_pause(
    idle: impl Fn() -> Option<Duration>,
    mut sleep: impl FnMut(Duration),
) -> Duration {
    let mut waited = Duration::ZERO;
    while waited < TYPING_WAIT_CAP {
        let Some(quiet) = idle() else { break };
        if quiet >= TYPING_QUIET {
            break;
        }
        let nap = (TYPING_QUIET - quiet).min(TYPING_WAIT_CAP - waited);
        sleep(nap);
        waited += nap;
    }
    waited
}

/// Time since the last physical key press or modifier change. The driver's
/// background input is posted to a process, not the HID system, so it never
/// counts as the person typing. No permission is needed to read this.
#[cfg(target_os = "macos")]
fn keyboard_idle() -> Option<Duration> {
    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGEventSourceSecondsSinceLastEventType(state: i32, event_type: u32) -> f64;
    }
    const HID_SYSTEM_STATE: i32 = 1;
    const KEY_DOWN: u32 = 10;
    const FLAGS_CHANGED: u32 = 12;
    // SAFETY: a pure query with plain-value arguments.
    let seconds = unsafe {
        CGEventSourceSecondsSinceLastEventType(HID_SYSTEM_STATE, KEY_DOWN).min(
            CGEventSourceSecondsSinceLastEventType(HID_SYSTEM_STATE, FLAGS_CHANGED),
        )
    };
    (seconds.is_finite() && seconds >= 0.0).then(|| Duration::from_secs_f64(seconds))
}

#[cfg(not(target_os = "macos"))]
fn keyboard_idle() -> Option<Duration> {
    None
}

/// Every integer `pid` anywhere in the arguments: `run_steps` nests actions.
fn mentioned_pids(value: &Value) -> Vec<i64> {
    fn walk(value: &Value, out: &mut Vec<i64>) {
        match value {
            Value::Object(map) => {
                for (key, value) in map {
                    if key == "pid"
                        && let Some(pid) = value.as_i64()
                    {
                        if !out.contains(&pid) {
                            out.push(pid);
                        }
                    } else {
                        walk(value, out);
                    }
                }
            }
            Value::Array(items) => items.iter().for_each(|item| walk(item, out)),
            _ => {}
        }
    }
    let mut out = Vec::new();
    walk(value, &mut out);
    out
}

/// Screenshots default to a model-sized long edge, and never exceed what the
/// control socket can carry.
fn bound_screenshot(tool: &str, args: &mut Map<String, Value>) {
    if !matches!(tool, "get_window_state" | "get_desktop_state") {
        return;
    }
    let requested = args.get("max_image_dimension").and_then(Value::as_u64);
    let bounded = match requested {
        None => DEFAULT_IMAGE_DIMENSION,
        Some(0) => MAX_IMAGE_DIMENSION,
        Some(n) => n.min(MAX_IMAGE_DIMENSION),
    };
    args.insert("max_image_dimension".into(), json!(bounded));
}

/// The driver's MCP result, relayed verbatim when it fits on the control
/// socket; otherwise its images are dropped with a note, never truncated.
fn fit_result(result: Value) -> Result<Value, ComputerError> {
    let wrapped = json!({"mcpToolResult": result});
    let size = serde_json::to_vec(&wrapped).map_or(usize::MAX, |bytes| bytes.len());
    if size <= MAX_RESULT_BYTES {
        return Ok(wrapped);
    }
    let mut result = wrapped["mcpToolResult"].clone();
    if let Some(content) = result.get_mut("content").and_then(Value::as_array_mut) {
        content.retain(|block| block["type"] != "image");
        content.push(json!({"type": "text", "text":
            "The screenshot was too large to relay and was dropped; ask again with a smaller \
             max_image_dimension, or use zoom on a region."}));
    }
    let wrapped = json!({"mcpToolResult": result});
    let size = serde_json::to_vec(&wrapped).map_or(usize::MAX, |bytes| bytes.len());
    if size <= MAX_RESULT_BYTES {
        return Ok(wrapped);
    }
    Err(ComputerError::driver(format!(
        "the result is {size} bytes, more than Diri can relay; narrow it (query, max_elements, \
         include_screenshot:false)"
    )))
}

/// `label` followed by an invisible tag drawn from `seed`.
fn tagged(label: &str, seed: u64) -> String {
    let mut name = label.to_owned();
    for i in 0..NAME_TAG_LEN {
        name.push(NAME_TAG[((seed >> (2 * i)) & 3) as usize]);
    }
    name
}

/// What a person sees of a driver session name.
#[cfg(all(test, unix))]
fn visible(name: &str) -> String {
    name.chars().filter(|c| !NAME_TAG.contains(c)).collect()
}

fn strip_session(mut schema: Value) -> Value {
    if let Some(properties) = schema["properties"].as_object_mut() {
        properties.remove("session");
    }
    schema
}

fn first_sentence(text: &str) -> String {
    let end = text
        .char_indices()
        .find(|(i, c)| {
            *c == '\n'
                || (*c == '.' && text[i + 1..].chars().next().is_none_or(char::is_whitespace))
        })
        .map_or(text.len(), |(i, _)| i);
    text[..end].trim().to_owned()
}

fn truncate_label(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_owned();
    }
    let mut out: String = text.chars().take(max.saturating_sub(1)).collect();
    out = out.trim_end().to_owned();
    out.push('…');
    out
}

fn is_executable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        path.metadata()
            .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

// The fake driver is a shell script.
#[cfg(all(test, unix))]
mod tests;

//! A live session: one child process on a PTY, watched.
//!
//! This is where the previous layers meet. A session appends everything the
//! child writes to its [`OutputLog`], feeds the same bytes to a
//! [`HeadlessScreen`], evaluates the screen against the agent's manifest, and
//! folds the result through a [`StatusReducer`]. The current status and the
//! output log are what everything else in the product reads.
//!
//! Who owns the PTY is a transport choice. A *direct* session owns it in
//! process — simple, and gone when this process is. A *held* session's PTY
//! belongs to a holder (see [`crate::holder`]): the session is then only a
//! client and a log tail, and the child survives this process dying. Held is
//! what the daemon uses; direct remains for tests and embedded callers.
//!
//! The pump runs on its own thread rather than the async runtime, because the
//! PTY read is a blocking syscall — the same reasoning that moved the test
//! servers off the cooperative pool earlier tonight.

mod process_facts;

use diri_platform::poll::AsRawIo;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime};

use diri_proto::frames::FrameType;
use diri_proto::remote_pty::{
    FullSnapshot, GridDelta, LaunchRequest, ProcessExit, RemoteCodec, RemoteMessage,
    RemoteProcessState,
};
use diri_proto::terminal::MouseModes;
use diri_proto::{NeedsInputDetail, SessionStatus};
use diri_terminal_state::GridMirror;

use crate::detect::ManifestEngine;
use crate::holder::{
    HolderClient, HolderExitMarker, HolderExitStatus, HolderLaunchSpec, HolderLauncher,
    HolderLiveness, HolderPaths, HolderStat,
};
use crate::log::OutputLog;
use crate::pty::{Exit, Pty, PtySpec};
use crate::remote::binding::{RemoteBinding, RemoteBindingStore};
use crate::remote::client::RemoteSessionClient;
use crate::remote::manager::{InstalledHelper, RemoteManager};
use crate::remote::stream::{OutputFrameAction, reconcile_output_frame};
use crate::screen::HeadlessScreen;
use crate::status::{Authority, ClaudeHook, ReducerOutcome, StatusReducer, StatusSignal};

/// How often the pump ticks when the child is quiet, so debounce timers still
/// advance and staleness is noticed.
const TICK_INTERVAL: Duration = Duration::from_millis(100);
/// Source of [`Shared::life`].
static NEXT_LIFE: AtomicU64 = AtomicU64::new(1);

/// Quiet-tick interval for a session that is neither attached, recently
/// touched, nor Working. Reducer ticks are no-ops outside Working, so with 30
/// idle background sessions this is the difference between ~300 wakeups plus
/// ~900 log syscalls a second and ~30.
const IDLE_TICK_INTERVAL: Duration = Duration::from_secs(1);

/// How long an attach poll or input write keeps a session on the fast tick.
const HOT_WINDOW_SECS: u64 = 30;

/// Maximum raw log tail replayed when starting or adopting a held session.
/// The same hard startup-work bound the Swift daemon enforced.
const REPLAY_BUDGET: usize = 256 << 10;
const MAX_REPLAY_BUDGET: usize = 32 << 20;

/// The normal startup bound is intentionally small, but an old checkpoint
/// format can require a one-time raw-log migration to rebuild scrollback.
/// Operators can raise the bound for that restart without changing the
/// steady-state cost; malformed values fall back to the default.
fn replay_budget() -> usize {
    std::env::var("DIRIJOR_REPLAY_BUDGET_BYTES")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .map_or(REPLAY_BUDGET, |value| {
            value.clamp(REPLAY_BUDGET, MAX_REPLAY_BUDGET)
        })
}

/// The session log size a Holder is launched with. `DIRIJOR_HOLDER_LOG_BYTES`
/// overrides it, no lower than a megabyte; tests use it to reach the log's
/// bound without printing tens of megabytes.
fn holder_log_capacity() -> i64 {
    std::env::var("DIRIJOR_HOLDER_LOG_BYTES")
        .ok()
        .and_then(|value| value.parse::<i64>().ok())
        .map_or(crate::holder::protocol::DEFAULT_DISK_CAPACITY, |value| {
            value.max(1 << 20)
        })
}

/// Quiet time after the last output before a screen checkpoint is written,
/// the Swift daemon's `checkpointSettleDelay`. Bursts coalesce into one
/// write; an idle screen is checkpointed within about a second.
const CHECKPOINT_SETTLE: Duration = Duration::from_secs(1);

/// Longest a dirty screen goes without a checkpoint while output keeps
/// arriving. The settle alone restarts on every chunk, so a TUI that animates
/// a spinner or an elapsed timer never went quiet and never checkpointed. An
/// Engine restart then cold-replayed from the last `CSI 2J`, which carries no
/// DEC private modes: a working Codex was adopted outside its alternate screen
/// with mouse reporting off, and the wheel scrolled replay debris locally
/// instead of reaching Codex.
const CHECKPOINT_MAX_STALENESS: Duration = Duration::from_secs(5);

/// How long a deferred spawn waits for the first client size before
/// launching at the estimated size anyway — an MCP-spawned agent may never
/// get a view. The Swift daemon's 400ms fallback window. Only a spawn with
/// no known size waits here: a caller-named size, or the size a client last
/// gave any session, launches at once.
const LAUNCH_FALLBACK: Duration = Duration::from_millis(400);

/// Outlasts the Holder's 10 s wait for a launchd job to call back
/// (`diri_pty::detached`), after which it starts the Agent directly.
const HOLDER_READY_TIMEOUT: Duration = Duration::from_secs(15);

/// How long a launch given up on still watches for its Holder to come up.
const LATE_HOLDER_WATCH: Duration = Duration::from_secs(60);

/// Quiet time between a submitted prompt's paste and its Enter. Gemini CLI
/// turns an Enter that lands within 40 ms of an untrusted paste into a
/// newline (paste protection, re-armed on its next React render), so at the
/// old 30 ms a follow-up sat unsent in the composer and merged with the next
/// one. The extra margin covers Node's event loop under load.
const PASTE_SUBMIT_GAP: Duration = Duration::from_millis(80);

/// Quiet time between holder liveness probes: a holder that died markerless
/// (SIGKILL, machine issues) must not leave a forever-live session behind.
/// Elapsed-based so the probe cadence is the same on fast and idle ticks.
const LIVENESS_INTERVAL: Duration = Duration::from_secs(2);

/// The probe cadence while the holder's output subscription is open. That
/// socket is itself a liveness signal — a holder that dies closes it, and the
/// pump probes the moment it does — so the probe is only a backstop here, for
/// a holder that is up but has lost its child without writing a marker.
const STREAMING_LIVENESS_INTERVAL: Duration = Duration::from_secs(10);

/// How long after output or input a shell's foreground group is sampled on
/// every tick. The echo of Enter reaches the pump before the shell has forked
/// and handed the terminal to the job, so the sample taken with that output
/// can still name the shell; the ticks that follow catch the job.
const FOREGROUND_SETTLE: Duration = Duration::from_secs(1);

/// How long a half-erased screen waits for the rest of its repaint.
///
/// A TUI repaint is not one write. Ink, Ratatui and friends erase the old
/// frame and draw the new one in separate `write`s, and a PTY hands each one
/// over the instant it lands — so a reader that publishes per read publishes
/// the half-erased screen in between, which is the flash users see as
/// flickering. A terminal emulator never shows that state because its reader
/// drains everything queued before it renders. Draining alone is not enough
/// here: the daemon is usually parked in `poll` and wakes on the *first* write
/// of a repaint, with the rest usually microseconds behind but occasionally a
/// scheduler quantum behind on a loaded machine. This is the quiet window that
/// lets the rest arrive. It is only ever waited out by a screen that just lost
/// content, so typed echo and additive scrolling are not slowed by it. The
/// wait returns as soon as bytes arrive; 16 ms is only its worst-case ceiling.
const OUTPUT_SETTLE: Duration = Duration::from_millis(16);

/// Ceiling on how long one batch may hold back a repaint. Output that never
/// goes quiet (a build log) would otherwise wait on `OUTPUT_SETTLE` forever.
/// One 120 Hz display interval, so continuous streaming cannot be held longer
/// than the renderer's own frame cadence.
const OUTPUT_BATCH_CEILING: Duration = Duration::from_millis(8);

/// How long a held pump waits for more output before it publishes a batch
/// that opened at least [`OUTPUT_BATCH_CEILING`] after the last publication.
///
/// The Holder's output stream cannot say a burst is over: a run read off it
/// ends when the socket is momentarily empty, and the next PTY read may be
/// microseconds behind. Waiting out the whole batch ceiling for the empty poll
/// that proves it put ~9 ms between every lone piece of output (a background
/// program's line, a spinner tick, a remote echo) and the screen. A short
/// quiet window still folds in the rest of a write that spans several PTY
/// reads, or several writes issued back to back, and anything that lost
/// content waits for its redraw as before ([`RepaintHold`]). Continuous
/// output stays capped at one publication per [`OUTPUT_BATCH_CEILING`].
const OUTPUT_QUIET: Duration = Duration::from_millis(1);

/// How long after a keystroke the output that follows it counts as its
/// answer. A shell's echo lands well under a millisecond after the write and a
/// Node TUI's repaint within a few; this is a ceiling on how stale an input may
/// be and still let output skip batching, not a wait.
const ECHO_WINDOW: Duration = Duration::from_millis(100);

/// Input the held pump owes an immediate publication.
///
/// A lone echo is the whole of what a keystroke produces, but a held pump
/// cannot tell it apart from the first write of a longer burst: the Holder may
/// have more a moment later. Without this, every echo waited out
/// [`OUTPUT_BATCH_CEILING`] for the empty poll that proves the burst ended,
/// which put ~9 ms of pure waiting between every keypress and its character.
/// Output that answers recent input is published the moment it is parsed,
/// provided the screen did not lose content doing it, since that is the
/// half-erased repaint batching exists to hide. A synchronized update
/// (DECSET 2026) the child closed is complete by its own declaration, so it
/// answers even when the redraw removed cells: Claude Code's placeholder and
/// shortcut hint disappearing as typing starts, a completion menu closing.
///
/// A TUI often answers one key in several writes (erase, redraw, then a
/// status row), so a keystroke buys up to [`ECHO_PUBLICATIONS`] immediate
/// publications within [`ECHO_WINDOW`], not one. Output that keeps coming
/// after that is batched as before.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct EchoRequest {
    at: Instant,
    /// The input was an editing key, whose echo legitimately removes cells.
    erases: bool,
    /// Immediate publications this input may still buy.
    publications: u8,
}

/// How many immediate publications one keystroke buys: an erase-and-redraw
/// answer plus a status row or two, the most a TUI writes for one key.
pub(crate) const ECHO_PUBLICATIONS: u8 = 4;

impl EchoRequest {
    fn for_input(bytes: &[u8], at: Instant) -> Self {
        // DEL, BS, ^W and ^U: the keys a line editor answers by erasing.
        let erases = bytes
            .iter()
            .any(|byte| matches!(byte, 0x7f | 0x08 | 0x17 | 0x15));
        Self {
            at,
            erases,
            publications: ECHO_PUBLICATIONS,
        }
    }

    fn expired(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.at) > ECHO_WINDOW
    }

    /// This request after one immediate publication, or `None` once it has
    /// bought all it may.
    fn spend(mut self) -> Option<Self> {
        self.publications = self.publications.saturating_sub(1);
        (self.publications > 0).then_some(self)
    }

    /// Whether output that took the screen from `filled_before` to
    /// `filled_after` filled cells is this input's complete answer. An
    /// editing key may clear up to one row, the most a line editor erases
    /// for one keypress. Any key may lose cells on the cursor's row alone
    /// (`line_edit`): a history entry shorter than the line it replaces, an
    /// autosuggestion the next letter no longer matches, a deleted
    /// character. Anything else that lost cells is mid-repaint, unless it
    /// ended on a closed synchronized update (`complete`).
    fn answered_by(
        &self,
        now: Instant,
        filled_before: usize,
        filled_after: usize,
        cols: usize,
        complete: bool,
        line_edit: bool,
    ) -> bool {
        let allowance = if self.erases { cols } else { 0 };
        !self.expired(now) && (complete || line_edit || filled_after + allowance >= filled_before)
    }
}

/// A destructive repaint gets one 60 Hz interval to recover from an erase.
/// This is deliberately separate from [`OUTPUT_BATCH_CEILING`], so a build log
/// that continuously adds content still publishes at up to 120 Hz.
const OUTPUT_REPAINT_CEILING: Duration = Duration::from_millis(16);

/// An entirely blank intermediate frame gets a little more grace than a
/// partial repaint. A loaded machine can deschedule a TUI between its clear
/// and redraw writes for longer than one display frame; publishing that state
/// is the most visible possible flash. Keep enough headroom beyond a typical
/// 30 ms scheduler pause for the resumed process to issue its redraw; a
/// program that intentionally clears and stops still appears within the
/// sub-100 ms perceptual-continuity bound.
///
/// This window is measured from the moment the screen actually went blank —
/// see [`feed_output_batch`] — not from the start of the batch that happened
/// to contain the erase.
const OUTPUT_BLANK_REPAINT_CEILING: Duration = Duration::from_millis(80);

/// Upper bound on a widened blank-repaint grace. Far beyond any perceptual
/// budget, so nothing but a test would ask for it.
const MAX_OUTPUT_BLANK_REPAINT_CEILING: Duration = Duration::from_secs(5);

/// The blank-repaint grace, widened when the environment asks for it.
///
/// A test that drives a real PTY on a contended CI runner cannot assert
/// anything about an 80 ms window: the runner can stall a shell for longer
/// than that between two writes, and the resulting failure says nothing about
/// the coalescing logic under test. Such a test widens the window instead, so
/// scheduler noise is small against it, and the invariant it asserts is the
/// real one.
///
/// Only ever raised, never lowered: a smaller value than the default would
/// mean shipping more flicker, so it is clamped away. Malformed values fall
/// back to the default.
fn blank_repaint_ceiling() -> Duration {
    std::env::var("DIRIJOR_BLANK_REPAINT_CEILING_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map_or(OUTPUT_BLANK_REPAINT_CEILING, |ms| {
            Duration::from_millis(ms).clamp(
                OUTPUT_BLANK_REPAINT_CEILING,
                MAX_OUTPUT_BLANK_REPAINT_CEILING,
            )
        })
}

/// Byte ceiling on one batch, matching `alacritty_terminal`'s
/// `MAX_LOCKED_READ`. A child that writes faster than it can be parsed must
/// not starve the grid indefinitely.
const OUTPUT_BATCH_BYTES: usize = 1 << 20;

/// How much of a held session's log the follow pump reads per pass. A full
/// read means more is already waiting, which is how that pump recognizes a
/// repaint it has only half consumed.
const LOG_READ_BUDGET: usize = 512 << 10;

/// How often status detection may run while output is still backed up. Reading
/// is what keeps the pump close behind the holder, and a screen that changed
/// twice within one frame is not two observations worth having.
const EVAL_INTERVAL: Duration = Duration::from_millis(16);

/// How far ahead of the pump a subscription may start and still be worth
/// taking. Beyond this the file is followed instead, which costs latency for a
/// moment rather than churning subscriptions that cannot be read yet.
const LIVE_HANDOVER_GAP: u64 = 256 << 10;

/// Bytes held-session pumps in this process skipped because the log had
/// already rotated past them. Every one is output the screen never saw, so
/// anything but zero is a bug; benches and tests read it to prove that.
static HELD_OUTPUT_SKIPPED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// See [`HELD_OUTPUT_SKIPPED`].
#[doc(hidden)]
pub fn held_output_skipped_bytes() -> u64 {
    HELD_OUTPUT_SKIPPED.load(Ordering::Relaxed)
}

/// What a session looks like from the outside.
#[derive(Clone, Debug)]
pub struct SessionView {
    pub remote_connection: Option<diri_proto::RemoteConnection>,
    pub attention_state: Option<diri_proto::attention::AttentionState>,
    pub id: String,
    pub status: SessionStatus,
    pub status_evidence: Option<diri_proto::StatusEvidence>,
    pub needs_input: Option<NeedsInputDetail>,
    pub last_turn_completed_at: Option<diri_proto::DateMillis>,
    pub title: Option<String>,
    pub title_source: Option<diri_proto::TitleSource>,
    /// Raw OSC title, kept separate so a captured prompt cannot hide a later name.
    pub terminal_title: Option<String>,
    /// A local shell's foreground program name (`vim`, `claude`), never its
    /// arguments. `None` at the prompt.
    pub foreground_program: Option<String>,
    /// The Agent manifest a shell's foreground program was recognised as.
    pub foreground_agent: Option<String>,
    /// A local shell's live working directory, which `cd` moves.
    pub terminal_cwd: Option<String>,
    /// The TCP ports a local shell's foreground job listens on, lowest first.
    pub foreground_ports: Vec<diri_proto::PortInfo>,
    /// Progress the terminal's program reported and has not cleared.
    pub terminal_progress: Option<diri_proto::TerminalProgress>,
    pub tail_offset: u64,
    pub exited: bool,
    /// How long the child ran, once this Engine saw a child it exec'd exit.
    pub ran: Option<Duration>,
}

/// Small input-side composer mirror used only until the first real prompt is
/// submitted. It avoids parsing an Agent's rendered screen or reading remote
/// transcript files, and disappears from the hot path after the title exists.
#[derive(Default)]
struct PromptInputState {
    draft: String,
}

impl PromptInputState {
    fn observe(&mut self, bytes: &[u8]) -> Option<String> {
        if matches!(bytes, b"\r" | b"\n") {
            let prompt = std::mem::take(&mut self.draft);
            return (!prompt.trim().is_empty()).then_some(prompt);
        }
        if bytes == [0x7f] || bytes == [0x08] {
            self.draft.pop();
            return None;
        }
        if bytes == [0x15] {
            self.draft.clear();
            return None;
        }
        if bytes == [0x17] {
            while self.draft.ends_with(char::is_whitespace) {
                self.draft.pop();
            }
            while self
                .draft
                .chars()
                .last()
                .is_some_and(|c| !c.is_whitespace())
            {
                self.draft.pop();
            }
            return None;
        }

        let bytes = bytes
            .strip_prefix(b"\x1b[200~")
            .and_then(|bytes| bytes.strip_suffix(b"\x1b[201~"))
            .unwrap_or(bytes);
        if bytes.iter().any(|byte| *byte == 0x1b || *byte < 0x09)
            || bytes.iter().any(|byte| (0x0e..0x20).contains(byte))
        {
            return None;
        }
        if let Ok(text) = std::str::from_utf8(bytes) {
            self.draft.push_str(text);
        }
        None
    }
}

/// The state the pump thread and the outside world share.
struct Shared {
    holder_identity: std::sync::OnceLock<(diri_proto::process::ProcessIdentity, u64)>,
    /// A local emulator reset the held pump owes on its next pass. The pump
    /// applies it between chunks and persists the boundary checkpoint.
    reset_requested: AtomicBool,
    /// A Clear Screen and Scrollback the held pump owes on its next pass,
    /// applied and checkpointed at a chunk boundary like a reset.
    clear_requested: AtomicBool,
    /// Advances on every applied local reset so attached clients receive a
    /// full grid instead of a diff against pre-reset cells.
    reset_generation: AtomicU64,
    /// The final retained terminal of a held child that genuinely exited,
    /// handed to the Registry exactly once for durable publication.
    completed: Mutex<Option<CompletedCapture>>,
    keyboard_known: AtomicBool,
    /// The PTY owner's last answer to "is the child reading a secret?",
    /// already vetoed by the alternate screen. See [`record_secret_input`].
    secret_input: AtomicBool,
    id: String,
    find_owner: String,
    find_capture_revision: AtomicU64,
    status: Mutex<SessionStatus>,
    needs_input: Mutex<Option<NeedsInputDetail>>,
    last_turn_completed_at: Mutex<Option<diri_proto::DateMillis>>,
    title: Mutex<Option<String>>,
    prompt_title: Mutex<Option<String>>,
    prompt_input: Mutex<PromptInputState>,
    log: Mutex<OutputLog>,
    screen: Mutex<HeadlessScreen>,
    /// Device pixels per cell this session's terminal sizes images with, so
    /// the PTY can report its text area in pixels; `None` for remote.
    cell_pixels: Option<(u16, u16)>,
    /// The newest size the PTY was given whose emulator reflow has not run
    /// yet. See [`MirrorResize`].
    requested_size: Mutex<Option<(u16, u16)>>,
    reducer: Mutex<StatusReducer>,
    /// How the child ended, once known (from `wait` or the exit marker).
    exit: Mutex<Option<Exit>>,
    exited: AtomicBool,
    stop: AtomicBool,
    /// Bumped whenever status, needs-input, or title actually change. The
    /// registry watcher compares this instead of cloning and JSON-serializing
    /// every record on every poll.
    state_version: AtomicU64,
    state_watcher: std::sync::OnceLock<Arc<crate::events::StateWake>>,
    /// Seconds since UNIX_EPOCH of the last attach-pump poll or input write.
    /// Keeps interactive sessions on the fast quiet-tick.
    last_hot: AtomicU64,
    /// Unlike `last_hot`, starts cold: restored/background sessions should not
    /// receive interactive scheduler priority until actually attached or used.
    last_interaction: AtomicU64,
    /// URLs scanned off the visible screen (PRs, previews, links).
    artifacts: Mutex<Vec<diri_proto::SessionArtifact>>,
    /// Closed while the child tree is SIGSTOPped. Writing into a stopped
    /// tree's PTY wedges (nobody drains the slave; the buffer fills), so
    /// input is queued instead and flushed right after SIGCONT.
    input_gate: Mutex<InputGate>,
    /// Bytes acknowledged while a deferred launch was pending that never
    /// reached the child (launch failed, or the post-exec flush did not
    /// finish). Zero when nothing was lost.
    lost_launch_input: std::sync::atomic::AtomicU64,
    /// The child's pid, for tree enumeration by the resource governor.
    child_pid: std::sync::atomic::AtomicI32,
    /// The remote Holder's grid is display-authoritative. Raw output still
    /// feeds `screen` for local status reduction and artifact detection.
    remote_grid: Mutex<Option<RemoteGridState>>,
    remote_output_offset: AtomicU64,
    /// How far a held pump has fed the Holder's output into `screen`. A
    /// line question is only read off the screen once it has caught up
    /// with what the Holder had written when it answered.
    held_screen_offset: AtomicU64,
    /// Output bytes a held pump has handed to `screen`, exit markers
    /// excluded. Benches and tests compare it with what the child wrote, so
    /// a read loop that skips anything cannot report a number.
    held_parsed_bytes: AtomicU64,
    /// Set while the held pump is waiting out the redraw of a repaint whose
    /// erase is already in `screen`. The pump publishes when it ends; anyone
    /// else waking clients meanwhile would show them the erased screen.
    awaiting_redraw: AtomicBool,
    /// A client was seeded from rows the diff baseline does not hold yet.
    /// The next publication is full, so rows that return to what the last
    /// publication sent (a repaint the seed caught erased) reach it too.
    full_publication_due: AtomicBool,
    grid_wake: GridWake,
    /// The manifest this session runs, for telemetry.
    agent: String,
    /// When this Engine launched the child; `None` for an adopted one, whose
    /// start this process never saw.
    launched_at: Option<Instant>,
    /// When the child was exec'd: `launched_at`, or later for a launch that
    /// waited for the client's size. `None` for an adopted child.
    exec_at: Mutex<Option<Instant>>,
    /// How long the child ran, from `exec_at` to the moment its exit was
    /// applied. Set once; a command session's tab policy reads it.
    ran: Mutex<Option<Duration>>,
    /// Set before an explicit stop, so its exit is not read as a crash.
    terminate_requested: AtomicBool,
    /// A remote stop is in flight. Its Helper `kill` takes the controller
    /// lease, so the revocation and refused reconnect that follow on the
    /// attach Bridge are the stop working, not a transport failure.
    remote_stopping: AtomicBool,
    /// The exit was recorded to telemetry; later observers stay quiet.
    exit_recorded: AtomicBool,
    /// The exit status a `returnToLoginShell` wrapper reported for its agent,
    /// which the PTY's own exit never carries: the login shell outlives it.
    agent_exit: Mutex<Option<i32>>,
    /// A program rang the bell since the Registry watcher last looked. A
    /// flag, so it never bumps the record or wakes anything by itself.
    bell: AtomicBool,
    /// The manifest's `relaunchNotice`, for a wrapped agent that declares one.
    relaunch_notice: Option<String>,
    /// The wrapped agent exited asking to be started again; the Registry
    /// watcher takes this and the control server relaunches the tab.
    relaunch_requested: AtomicBool,
    /// The wrapped agent exited since the Registry last folded this session.
    /// Anything the agent reported about its own live work (background
    /// shells) went with it.
    agent_ended: AtomicBool,
    /// Wrapped Agents that have ended in this process, for [`Session::agent_life`].
    agent_exits: AtomicU64,
    /// Unique per launch or adoption, for [`Session::agent_life`].
    life: u64,
    /// The latest keystroke whose echo the held pump has not published yet.
    echo_request: Mutex<Option<EchoRequest>>,
    /// Rings the held pump out of an idle park; see [`PumpWake`].
    pump_wake: PumpWake,
    /// This session's idle history swap, made at its first page-out (see
    /// [`crate::history_swap`]) and kept so later page-outs add to it.
    history_swap: Mutex<Option<Arc<crate::history_swap::SwapFile>>>,
    page_out_requested: AtomicBool,
    /// Set while a held pump runs or is parked; see [`HeldPumpLatch`].
    held_pump: HeldPumpLatch,
    /// What the last foreground sample of a shell found: 0 unknown, 1 the
    /// shell itself, 2 a job. Only a job can change without moving bytes,
    /// so only then does an idle pump keep its slow sampling backstop.
    foreground_job: std::sync::atomic::AtomicU8,
    /// What a local shell is running and where it is. Stays empty for Agent
    /// sessions and for remote shells, whose processes are not on this host.
    foreground: Mutex<ForegroundProgram>,
    /// The `OSC 9;4` progress this session publishes. See [`observe_progress`].
    progress: Mutex<ProgressTrack>,
    /// What the program says it is doing with `OSC 7501`. See
    /// [`observe_program_status`].
    program_status: Mutex<ProgramStatusTrack>,
    /// The shell has no job and is asking for a line itself, as of the last
    /// local foreground sample. See [`shell_prompts_in_command`].
    builtin_prompt: AtomicBool,
    /// Agents a shell recognises in its foreground, by the program name a
    /// user types to start them. Empty for every session but a shell.
    known_agents: Vec<KnownAgent>,
}

/// A shell's foreground program and live directory, as last sampled.
#[derive(Default)]
struct ForegroundProgram {
    /// The foreground job's process group; `None` at the prompt.
    #[cfg(unix)]
    group: Option<i32>,
    #[cfg(unix)]
    group_seen_at: Option<Instant>,
    /// The job's program name, read once per group.
    name: Option<String>,
    /// The Agent that name was recognised as, decided with it.
    agent: Option<ForegroundAgent>,
    cwd: Option<String>,
    #[cfg(unix)]
    cwd_read_at: Option<Instant>,
    /// The TCP ports the job listens on: a dev server's address.
    ports: Vec<diri_proto::PortInfo>,
    #[cfg(unix)]
    ports_read_at: Option<Instant>,
    /// The Agent manifest the screen is read with while the reducer is lent.
    read_as: Option<String>,
}

/// An Agent recognised in a shell's foreground.
#[derive(Clone, Copy)]
#[cfg_attr(not(unix), allow(dead_code))]
enum ForegroundAgent {
    /// One with a launch manifest, by its index in `known_agents`.
    Manifest(usize),
    /// One the recognition catalog names, whose status follows its output.
    Activity(&'static str),
}

/// How a shell's status is read while an Agent holds its foreground.
#[cfg_attr(not(unix), allow(dead_code))]
enum Lend<'a> {
    Screen(&'a KnownAgent),
    Activity(&'static str),
}

/// What the program `name` leading group `group` is, if an Agent: a
/// manifest's own binary first, then the recognition catalog, whose entries
/// that share a manifest's id are read with that manifest. The npm package is
/// read only for a short name that needs one.
#[cfg(unix)]
fn recognize_agent(known: &[KnownAgent], name: &str, group: i32) -> Option<ForegroundAgent> {
    if let Some(index) = known.iter().position(|agent| agent.binary == name) {
        return Some(ForegroundAgent::Manifest(index));
    }
    let id = crate::recognition::recognize(name, || {
        diri_pty::foreground::npm_package(group as u32)
            .ok()
            .flatten()
    })?;
    Some(
        match known.iter().position(|agent| agent.manifest_id == id) {
            Some(index) => ForegroundAgent::Manifest(index),
            None => ForegroundAgent::Activity(id),
        },
    )
}

/// An Agent a shell can recognise in its foreground.
struct KnownAgent {
    #[cfg(unix)]
    binary: String,
    manifest_id: String,
    manifest_version: String,
    /// Whether the manifest has screen rules to read the Agent's status by.
    /// Without them the shell's own job tracking is the better answer.
    #[cfg(unix)]
    reads_screen: bool,
}

/// How long a job holds the foreground before the tab is named after it.
/// Tab titles animate when they change; `git status` or `ls` would otherwise
/// flash their name and animate straight back to the folder's.
#[cfg(unix)]
const JOB_NAME_DELAY: Duration = Duration::from_millis(300);

/// How long a new job's name is retried while its leader still carries the
/// shell's own name, having forked but not yet exec'd. A job that really is
/// the shell (`zsh` typed in zsh) stays unnamed after this.
#[cfg(unix)]
const JOB_NAME_SETTLE: Duration = Duration::from_secs(2);

/// How often an idle shell's working directory is read again. `cd` moves no
/// process group, so this is what notices it; a user cannot type a command
/// and look at the tab faster than this.
#[cfg(unix)]
const SHELL_CWD_REFRESH: Duration = Duration::from_millis(500);

/// How often a running job's listening ports are read again. A dev server
/// opens its port some time after it starts (a bundler compiles first), and
/// says so on screen, so the samples its output triggers find it within this.
#[cfg(unix)]
const JOB_PORTS_REFRESH: Duration = Duration::from_secs(1);
/// How long reported progress stands without another report, when no shell
/// job is known to own it. A program that dies mid-build never sends the
/// `9;4;0` that clears it. Ghostty drops a silent report after the same 15 s.
const PROGRESS_STALE: Duration = Duration::from_secs(15);

/// The progress a session publishes, and what it was last derived from.
#[derive(Default)]
struct ProgressTrack {
    published: Option<diri_proto::TerminalProgress>,
    /// The screen's report count when last read, so a repeat of the same
    /// value still counts as the program being alive.
    reports_seen: u64,
    reported_at: Option<Instant>,
    /// A shell's foreground job at the last sample. Progress reported while
    /// a job runs ends with that job, not with a timeout: a long link step
    /// can go quiet for a minute and still be the same build.
    job: Option<i32>,
}

/// The `OSC 7501` summary a session last derived, and whether the reducer
/// has been told. A leaf lock: nothing else is taken while it is held.
#[derive(Default)]
struct ProgramStatusTrack {
    generation_seen: u64,
    published: Option<diri_terminal_state::ProgramRecord>,
    /// Why nothing reports any more, while `published` is `None`.
    removal: Option<diri_terminal_state::ProgramRemoval>,
    unreduced: bool,
}

impl ProgramStatusTrack {
    /// The progress a reporting program shows: `None` while nothing reports,
    /// else what its record carries. Once a program reports with `OSC 7501`
    /// its record owns progress, and `OSC 9;4` no longer shows; a mapped
    /// percent would contradict the record the program keeps.
    #[allow(clippy::option_option)]
    fn progress(&self) -> Option<Option<diri_proto::TerminalProgress>> {
        use diri_proto::TerminalProgressState as State;
        use diri_terminal_state::ProgramState;
        let record = self.published.as_ref()?;
        let state = match record.state {
            ProgramState::Working => State::Normal,
            ProgramState::Blocked => State::Paused,
            _ => return Some(None),
        };
        Some(
            record
                .progress
                .map(|percent| diri_proto::TerminalProgress { state, percent }),
        )
    }
}

struct RemoteGridState {
    reset_required: bool,
    reset_staged: Option<diri_proto::remote_pty::TerminalResetState>,
    reset_committed: Option<diri_proto::remote_pty::TerminalResetState>,
    keyboard: RemoteKeyboardProjection,
    connection: diri_proto::RemoteConnection,
    mirror: GridMirror,
    revision: u64,
    pending: Option<diri_proto::grid::GridUpdate>,
}

#[derive(Debug)]
pub(crate) struct InputModesUnavailable;
impl std::fmt::Display for InputModesUnavailable {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("enhanced keyboard state is unavailable; input was not sent")
    }
}
impl std::error::Error for InputModesUnavailable {}

/// Input that did not fully reach the child: exactly the first `delivered`
/// of `total` bytes did. Retrying must resend only the tail.
#[derive(Debug)]
pub(crate) struct PartialInputDelivery {
    pub delivered: u64,
    pub total: u64,
    pub reason: String,
}
impl std::fmt::Display for PartialInputDelivery {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "input delivered {} of {} bytes: {}",
            self.delivered, self.total, self.reason
        )
    }
}
impl std::error::Error for PartialInputDelivery {}

impl PartialInputDelivery {
    fn into_io(self) -> std::io::Error {
        std::io::Error::other(self)
    }
}

/// One bounded staged input-state record, committed with its matching grid.
#[derive(Default)]
struct RemoteKeyboardProjection {
    enhanced: bool,
    required: bool,
    staged: Option<diri_proto::remote_pty::InputModes>,
    committed: Option<diri_proto::terminal_input::KeyboardState>,
}

impl RemoteKeyboardProjection {
    fn state_for(
        &self,
        sequence: u64,
    ) -> std::io::Result<Option<diri_proto::terminal_input::KeyboardState>> {
        if !self.required {
            return Ok(None);
        }
        self.staged
            .filter(|state| {
                state.sequence == sequence
                    && (self.enhanced
                        || state
                            .keyboard
                            .is_some_and(|keyboard| keyboard.enhancements.is_none()))
            })
            .map(|state| state.keyboard)
            .ok_or_else(|| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "grid publication has no matching keyboard state",
                )
            })
    }

    fn commit(&mut self, state: Option<diri_proto::terminal_input::KeyboardState>) {
        self.committed = state;
        self.staged = None;
    }
}

impl Shared {
    fn request_echo(&self, bytes: &[u8]) {
        *self.echo_request.lock().expect("echo request") =
            Some(EchoRequest::for_input(bytes, Instant::now()));
    }

    /// Spends one of the pending keystroke's immediate publications when
    /// `answered` says this output answers it. An expired request is dropped
    /// either way.
    fn take_echo_if(&self, answered: impl FnOnce(&EchoRequest) -> bool) -> bool {
        let mut request = self.echo_request.lock().expect("echo request");
        let Some(pending) = *request else {
            return false;
        };
        if answered(&pending) {
            *request = pending.spend();
            return true;
        }
        if pending.expired(Instant::now()) {
            *request = None;
        }
        false
    }

    fn bump_state_version(&self) {
        self.state_version.fetch_add(1, Ordering::SeqCst);
        self.wake_state_watcher();
    }

    fn wake_state_watcher(&self) {
        if let Some(watcher) = self.state_watcher.get() {
            watcher.notify();
        }
    }

    fn note_hot(&self) {
        let now = unix_secs();
        self.last_hot.store(now, Ordering::Relaxed);
        self.last_interaction.store(now, Ordering::Relaxed);
        // A touched session ticks fast again; a parked pump has to hear it.
        self.pump_wake.ring();
    }

    /// Fast quiet-tick while the session is attached/touched or Working;
    /// everything else can wait a second.
    fn wants_fast_tick(&self) -> bool {
        if self.was_recently_touched() {
            return true;
        }
        matches!(
            *self.status.lock().expect("status"),
            SessionStatus::Working | SessionStatus::Starting
        )
    }

    fn was_recently_touched(&self) -> bool {
        let last = self.last_interaction.load(Ordering::Relaxed);
        last != 0 && unix_secs().saturating_sub(last) <= HOT_WINDOW_SECS
    }

    fn quiet_tick(&self) -> Duration {
        if self.wants_fast_tick() {
            TICK_INTERVAL
        } else {
            IDLE_TICK_INTERVAL
        }
    }
}

fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// How long an idle held pump sleeps when nothing at all is pending: a
/// backstop, not a tick. Output, input, hooks, a stop or a hangup wake it at
/// once; this only bounds how late a Holder that is up but lost its child
/// without an exit marker is noticed.
const IDLE_PARK: Duration = Duration::from_secs(300);

/// The doorbell of a parked held pump: an `EVFILT_USER` event on the pump's
/// own log-watch kqueue, so waking costs no descriptor. Whoever changes what
/// the pump's idle decision depends on (a touch, an out-of-band status
/// signal, a stop) rings it.
#[derive(Default)]
struct PumpWake {
    /// The pump's kqueue while it runs; -1 otherwise. Cleared under the lock
    /// before the kqueue closes, so a ring never reaches a reused descriptor.
    kq: Mutex<i32>,
}

impl Shared {
    /// Holds the history swap open for a read of many paged-out blocks (a
    /// checkpoint export); `None` when nothing was ever paged out.
    fn history_reading(&self) -> Option<crate::history_swap::Reading> {
        let swap = self.history_swap.lock().expect("history swap").clone()?;
        Some(crate::history_swap::Reading::new(swap))
    }
}

impl PumpWake {
    fn set(&self, kq: i32) {
        *self.kq.lock().expect("pump wake") = kq;
    }

    fn ring(&self) {
        #[cfg(target_os = "macos")]
        {
            let kq = self.kq.lock().expect("pump wake");
            if *kq >= 0 {
                let event = libc::kevent {
                    ident: log_watch::WAKE_IDENT,
                    filter: libc::EVFILT_USER,
                    flags: 0,
                    fflags: libc::NOTE_TRIGGER,
                    data: 0,
                    udata: std::ptr::null_mut(),
                };
                // SAFETY: one initialized change on a live kqueue (held open
                // by the pump until it clears this under the same lock).
                unsafe { libc::kevent(*kq, &event, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
            }
        }
    }
}

/// Whether a held pump is still running, parked turns included: what a join
/// of the session's pump waits for once the thread that started it has
/// returned, since a parked pump continues on threads of its own.
#[derive(Default)]
struct HeldPumpLatch {
    running: Mutex<bool>,
    ended: Condvar,
}

impl HeldPumpLatch {
    fn begin(&self) {
        *self.running.lock().expect("held pump") = true;
    }

    fn end(&self) {
        *self.running.lock().expect("held pump") = false;
        self.ended.notify_all();
    }

    /// Waits for a held pump to finish. Callers set `stop` and ring the
    /// doorbell first, which brings a parked pump back to see it.
    fn wait_ended(&self) {
        let running = self.running.lock().expect("held pump");
        let _ended = self
            .ended
            .wait_while(running, |running| *running)
            .expect("held pump");
    }
}

/// Clears [`PumpWake`] when the pump ends, before its kqueue closes.
struct PumpWakeRegistration<'a>(&'a PumpWake);

impl Drop for PumpWakeRegistration<'_> {
    fn drop(&mut self) {
        self.0.set(-1);
    }
}

/// What the grid pump compares between ticks to decide whether anything
/// observable changed. Default is "never seen anything".
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct GridSignature {
    pub reset_generation: u64,
    pub keyboard: Option<diri_proto::terminal_input::KeyboardState>,
    pub content_seq: u64,
    pub size: (usize, usize),
    pub cursor: (u16, u16, bool),
    pub alt_screen: bool,
    pub mouse: MouseModes,
}

/// Event source for the attachment writer. PTY readers advance it only after
/// the authoritative grid changes, so a quiet attached terminal has no
/// frame-rate polling cost.
#[derive(Clone)]
pub(crate) struct GridWake {
    inner: Arc<GridWakeInner>,
}

struct GridWakeInner {
    state: Mutex<GridWakeState>,
    changed: Condvar,
    echo: EchoTiming,
}

/// Engine-side keystroke timing for telemetry, lock-free: the first input of
/// a burst, the first PTY output after it (`input.echo.engine`: the Holder,
/// the PTY and the agent's own reaction) and the first attach frame published
/// after that output (`input.echo.publish`: batching and coalescing here).
/// Times are µs since [`echo_epoch`] + 1; 0 means none pending.
struct EchoTiming {
    written: AtomicU64,
    output: AtomicU64,
    class: diri_telemetry::AgentClass,
}

/// Longer than this is not an echo; a stale input is replaced.
const ECHO_TIMING_MAX: Duration = Duration::from_secs(2);

fn echo_epoch_us() -> u64 {
    static EPOCH: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    let epoch = *EPOCH.get_or_init(Instant::now);
    u64::try_from(epoch.elapsed().as_micros())
        .unwrap_or(u64::MAX - 1)
        .saturating_add(1)
}

impl EchoTiming {
    fn engine_metric(&self) -> &'static str {
        use diri_telemetry::AgentClass;
        match self.class {
            AgentClass::Claude => "input.echo.engine.claude",
            AgentClass::Codex => "input.echo.engine.codex",
            AgentClass::Cursor => "input.echo.engine.cursor",
            AgentClass::Gemini => "input.echo.engine.gemini",
            AgentClass::Shell => "input.echo.engine.shell",
            AgentClass::Other => "input.echo.engine.other",
        }
    }

    fn note_input(&self) {
        if !diri_telemetry::is_enabled() {
            return;
        }
        let now = echo_epoch_us();
        let written = self.written.load(Ordering::Acquire);
        let max = u64::try_from(ECHO_TIMING_MAX.as_micros()).unwrap_or(u64::MAX);
        if written == 0 || now.saturating_sub(written) > max {
            self.output.store(0, Ordering::Release);
            self.written.store(now, Ordering::Release);
        }
    }

    /// One atomic load unless a keystroke is waiting for its output.
    fn note_output(&self) {
        let written = self.written.load(Ordering::Acquire);
        if written == 0 {
            return;
        }
        let now = echo_epoch_us();
        if self
            .output
            .compare_exchange(0, now, Ordering::AcqRel, Ordering::Relaxed)
            .is_ok()
        {
            let elapsed = Duration::from_micros(now.saturating_sub(written));
            if elapsed <= ECHO_TIMING_MAX {
                diri_telemetry::observe("input.echo.engine", elapsed);
                diri_telemetry::observe(self.engine_metric(), elapsed);
            }
        }
    }

    fn note_published(&self) {
        let output = self.output.load(Ordering::Acquire);
        if output == 0 {
            return;
        }
        self.output.store(0, Ordering::Release);
        self.written.store(0, Ordering::Release);
        let elapsed = Duration::from_micros(echo_epoch_us().saturating_sub(output));
        if elapsed <= ECHO_TIMING_MAX {
            diri_telemetry::observe("input.echo.publish", elapsed);
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct GridWakeEvent {
    pub generation: u64,
    pub interactive: bool,
}

struct GridWakeState {
    generation: u64,
    interactive_budget: u8,
}

/// Publications per input that may bypass the attach pump's coalescing: one
/// can be a trailing change already in flight, the rest are the terminal's
/// response, which the session pump publishes in up to
/// [`ECHO_PUBLICATIONS`] parts.
const INTERACTIVE_GRID_BUDGET: u8 = 1 + ECHO_PUBLICATIONS;

impl GridWake {
    #[cfg(test)]
    fn new() -> Self {
        Self::for_agent("")
    }

    fn for_agent(manifest_id: &str) -> Self {
        Self {
            inner: Arc::new(GridWakeInner {
                state: Mutex::new(GridWakeState {
                    generation: 0,
                    interactive_budget: 0,
                }),
                changed: Condvar::new(),
                echo: EchoTiming {
                    written: AtomicU64::new(0),
                    output: AtomicU64::new(0),
                    class: diri_telemetry::agent_class(manifest_id),
                },
            }),
        }
    }

    /// A keystroke was written to the child; see [`EchoTiming`].
    fn note_input_for_telemetry(&self) {
        self.inner.echo.note_input();
    }

    /// The child produced output; see [`EchoTiming`].
    fn note_output_for_telemetry(&self) {
        self.inner.echo.note_output();
    }

    /// A frame carrying the child's latest output was queued to attached
    /// clients; see [`EchoTiming`].
    pub(crate) fn note_published_for_telemetry(&self) {
        self.inner.echo.note_published();
    }

    pub(crate) fn notify(&self) {
        trace_hop!(GridPublished);
        let mut state = self.inner.state.lock().expect("grid wake");
        state.generation = state.generation.saturating_add(1);
        self.inner.changed.notify_all();
    }

    fn prioritize_interactive_changes(&self) {
        let mut state = self.inner.state.lock().expect("grid wake");
        state.interactive_budget = INTERACTIVE_GRID_BUDGET;
        self.inner.changed.notify_all();
    }

    pub(crate) fn consume_interactive_priority(&self) {
        let mut state = self.inner.state.lock().expect("grid wake");
        state.interactive_budget = state.interactive_budget.saturating_sub(1);
    }

    pub(crate) fn generation(&self) -> u64 {
        self.inner.state.lock().expect("grid wake").generation
    }

    pub(crate) fn wait_for_change(&self, observed: u64, timeout: Duration) -> GridWakeEvent {
        let state = self.inner.state.lock().expect("grid wake");
        if state.generation != observed {
            return grid_wake_event(&state, observed);
        }
        let (state, _) = self
            .inner
            .changed
            .wait_timeout_while(state, timeout, |state| state.generation == observed)
            .expect("grid wake");
        grid_wake_event(&state, observed)
    }

    pub(crate) fn same_source(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.inner, &other.inner)
    }
}

fn grid_wake_event(state: &GridWakeState, observed: u64) -> GridWakeEvent {
    GridWakeEvent {
        generation: state.generation,
        interactive: state.interactive_budget > 0 && state.generation != observed,
    }
}

pub(crate) struct TerminalPublication {
    pub grid: Option<diri_proto::grid::GridUpdate>,
    pub modes: (bool, bool, MouseModes),
    pub keyboard: Option<diri_proto::terminal_input::KeyboardState>,
    pub secret_input: bool,
}

pub(crate) struct AttachmentSeed {
    pub grid: diri_proto::grid::GridUpdate,
    pub modes: (bool, bool, MouseModes),
    pub secret_input: bool,
    pub signature: GridSignature,
    pub wake: GridWake,
    pub wake_generation: u64,
}

/// Who owns the PTY.
enum Transport {
    /// This process does; dropping the session kills the child.
    Direct(Arc<Mutex<Pty>>),
    /// A holder process does; this session is a socket client and a log
    /// tail, and the child outlives it.
    Held(HolderClient),
    /// A remote Holder owns the PTY. Dropping this transport closes only the
    /// SSH Bridge; explicit termination is the only path that kills Agent.
    Remote(Arc<RemoteSessionClient>),
}

pub struct Session {
    shared: Arc<Shared>,
    transport: Transport,
    pump: Option<JoinHandle<()>>,
    manifest_id: String,
    /// Present while the exec is deferred to the first settled client size.
    deferred: Option<Arc<DeferredLaunch>>,
}

/// An emulator reflow owed after [`Session::resize_pty`]. Applying it reflows
/// to the newest size the PTY was given, not necessarily the one that
/// created it: two resizes racing to the screen lock still leave the mirror
/// at the PTY's size, and a reflow that finds a newer one already applied
/// does nothing, so a burst of drag steps reflows once per lock turn rather
/// than once per step.
pub(crate) struct MirrorResize {
    shared: Arc<Shared>,
}

/// What XTVERSION reports for a local terminal.
const TERMINAL_VERSION: &str = concat!("diri ", env!("DIRI_APP_VERSION"));

/// The palette the App paints local terminals with, from the last
/// `terminal.configure`. One per Engine: every local terminal shares the
/// App's theme.
static TERMINAL_PALETTE: std::sync::RwLock<Option<diri_proto::TerminalPalette>> =
    std::sync::RwLock::new(None);

pub(crate) fn terminal_palette() -> Option<diri_proto::TerminalPalette> {
    *TERMINAL_PALETTE
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(crate) fn set_terminal_palette(palette: Option<diri_proto::TerminalPalette>) {
    *TERMINAL_PALETTE
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = palette;
}

impl MirrorResize {
    /// Reflows the emulator and returns the in-band size report a program
    /// asked for with DECSET 2048, which the caller writes to the PTY.
    #[must_use]
    pub(crate) fn apply(self) -> Vec<u8> {
        let mut screen = self.shared.screen.lock().expect("screen");
        let Some((cols, rows)) = self
            .shared
            .requested_size
            .lock()
            .expect("requested size")
            .take()
        else {
            return Vec::new();
        };
        screen.resize(cols as usize, rows as usize);
        let reports = screen.take_unsolicited();
        drop(screen);
        // A TUI answers the resize by clearing and redrawing. If the clear is
        // already parsed, the held pump publishes once the redraw lands.
        if !self.shared.awaiting_redraw.load(Ordering::SeqCst) {
            self.shared.grid_wake.notify();
        }
        reports
    }
}

/// A history read pinned to this Session's state and remote incarnation.
/// Acquire it under the Registry lock, then release that lock before waiting
/// for SSH. Keeping these handles alive does not keep a removed Session's
/// pump running or retarget a request to its replacement.
pub(crate) struct ScrollbackReader {
    shared: Arc<Shared>,
    remote: Option<Arc<RemoteSessionClient>>,
}

impl ScrollbackReader {
    pub(crate) fn capture_find(
        self,
    ) -> Result<diri_proto::CaptureFindResult, diri_proto::ControlError> {
        if let Some(client) = &self.remote {
            let is_alt_screen = self.shared.screen.lock().expect("screen").is_alt_screen();
            let cells = capture_remote_find_cells(|first_row, max_rows| {
                client.read_scrollback_cells(first_row, max_rows).ok()
            })
            .map_err(|error| diri_proto::ControlError::new("find_capture_unavailable", error))?;
            return Ok(diri_proto::CaptureFindResult {
                history_origin: None,
                owner: self.shared.find_owner.clone(),
                capture_revision: self
                    .shared
                    .find_capture_revision
                    .fetch_add(1, Ordering::Relaxed),
                session_id: diri_proto::SessionId(self.shared.id.clone()),
                is_alt_screen,
                visible_rows: usize::try_from(cells.total_rows - cells.live_start_row)
                    .unwrap_or_default(),
                partial: cells.first_row > 0,
                cells,
            });
        }
        let mut screen = self.shared.screen.lock().expect("screen");
        let (cols, visible_rows) = screen.size();
        if cols.saturating_mul(visible_rows) > diri_proto::FIND_CAPTURE_MAX_CELLS {
            return Err(diri_proto::ControlError::new(
                "find_capture_too_large",
                "This terminal is too large for a retained search view",
            ));
        }
        let cells = screen.find_capture_cells();
        // The capture decoded up to 8,192 history rows; an idle session would
        // otherwise keep them until its next output.
        screen.release_history_read_cache();
        let cells = cells
            .map_err(|error| diri_proto::ControlError::new("find_capture_too_large", error))?;
        let first = cells.first_row;
        let history_origin = Some(screen.history_origin());
        Ok(diri_proto::CaptureFindResult {
            history_origin,
            owner: self.shared.find_owner.clone(),
            capture_revision: self
                .shared
                .find_capture_revision
                .fetch_add(1, Ordering::Relaxed),
            session_id: diri_proto::SessionId(self.shared.id.clone()),
            is_alt_screen: screen.is_alt_screen(),
            visible_rows,
            partial: first > 0,
            cells,
        })
    }

    /// One page of Find over this terminal's whole history. Remote sessions
    /// keep searching the capture their Holder serves (`capture_find`): the
    /// Helper has no history search, and paging every row over SSH would
    /// cost more than the search.
    pub(crate) fn find_history(
        self,
        params: &diri_proto::find::FindHistoryParams,
    ) -> Result<diri_proto::find::FindHistoryResult, diri_proto::ControlError> {
        if self.remote.is_some() {
            return Err(diri_proto::ControlError::new(
                "find_history_unsupported",
                "History search runs on the remote host's capture",
            ));
        }
        crate::find_history::find_history_page(params, || {
            self.shared.screen.lock().expect("screen")
        })
    }

    pub(crate) fn read(
        self,
        first_row: i64,
        max_rows: i64,
    ) -> diri_proto::ReadScrollbackCellsResult {
        if let Some(client) = self.remote
            && let Ok(result) = client.read_scrollback_cells(first_row, max_rows)
        {
            return result;
        }
        self.shared
            .screen
            .lock()
            .expect("screen")
            .scrollback_cells(first_row, max_rows)
    }
}

impl crate::global_search::SearchScreen for ScrollbackReader {
    fn screen(&self) -> std::sync::MutexGuard<'_, HeadlessScreen> {
        self.shared.screen.lock().expect("screen")
    }

    /// A remote session's Engine-side screen mirrors only what is visible;
    /// its history is on the host (see `find_history`).
    fn screen_only(&self) -> bool {
        self.remote.is_some()
    }
}

/// Rows one remote scrollback request may carry (`ScrollbackRequest::validate`).
const REMOTE_FIND_CHUNK_ROWS: i64 = 1024;
/// Chunk reads allowed per capture: enough for the largest capture plus a few
/// catch-up reads, and a bound on how long a streaming terminal is chased.
const REMOTE_FIND_MAX_READS: usize = 16;

/// Builds a find capture for a remote session from the history rows its Holder
/// already serves on demand, so Find searches what scrolling can reach instead
/// of only the mirrored screen. No Helper protocol is involved beyond the
/// existing scrollback request.
///
/// The client requires one coherent tail: rows `first..total` with the visible
/// grid last. Chunks are read upward; absolute rows never renumber, so output
/// that arrives in between only adds rows at the end, which a further read
/// picks up. Rows a full-screen program repaints between two reads can be a
/// frame apart, as they can in any capture of a live terminal; the client
/// already checks live-grid matches against the grid it is painting.
fn capture_remote_find_cells(
    mut read: impl FnMut(i64, i64) -> Option<diri_proto::ReadScrollbackCellsResult>,
) -> Result<diri_proto::ReadScrollbackCellsResult, &'static str> {
    const UNAVAILABLE: &str = "History search is unavailable on this host right now";
    let probe = read(0, 1).ok_or(UNAVAILABLE)?;
    let cols = usize::try_from(probe.cols)
        .ok()
        .filter(|cols| *cols > 0)
        .ok_or("Invalid capture width")?;
    let budget = (diri_proto::FIND_CAPTURE_MAX_CELLS / cols).min(diri_proto::FIND_CAPTURE_MAX_ROWS);
    let visible = usize::try_from(probe.total_rows - probe.live_start_row).unwrap_or(usize::MAX);
    if budget < visible {
        return Err("This terminal is too large for a retained search view");
    }

    let first_wanted = (probe.total_rows - budget as i64).max(0);
    let mut rows: std::collections::VecDeque<Vec<diri_proto::grid::GridCell>> =
        std::collections::VecDeque::new();
    let mut metadata = std::collections::VecDeque::new();
    let mut annotated = true;
    let mut next = first_wanted;
    let mut last = probe;
    let mut reads = 0;
    while next < last.total_rows {
        reads += 1;
        if reads > REMOTE_FIND_MAX_READS {
            return Err("The terminal is printing too fast to search. Try again in a moment");
        }
        let chunk =
            read(next, (last.total_rows - next).min(REMOTE_FIND_CHUNK_ROWS)).ok_or(UNAVAILABLE)?;
        let count = usize::try_from(chunk.row_count).unwrap_or_default();
        if chunk.first_row != next || count == 0 || chunk.cols != last.cols {
            // Trimmed history, a reset, or a resize: the rows read so far no
            // longer belong to one terminal.
            return Err("The terminal changed while it was being searched. Try again");
        }
        let decoded = diri_proto::grid::GridRowCodec::decode_rows_bounded(
            &chunk.payload,
            count,
            cols,
            count.saturating_mul(cols),
        )
        .map_err(|_| "Invalid capture cells")?;
        if decoded.iter().any(|row| row.len() != cols) {
            return Err("Invalid capture row width");
        }
        // Older Helpers send no row metadata; the client accepts none at all
        // but not a partial set.
        annotated &= chunk.metadata.len() == count;
        if annotated {
            metadata.extend(chunk.metadata.iter().cloned());
        }
        rows.extend(decoded);
        next += count as i64;
        last = chunk;
    }

    // Catching up may have read past the budget; the newest rows are the ones
    // that include the screen.
    while rows.len() > budget {
        rows.pop_front();
        metadata.pop_front();
    }
    let rows = Vec::from(rows);
    Ok(diri_proto::ReadScrollbackCellsResult {
        metadata: if annotated {
            Vec::from(metadata)
        } else {
            Vec::new()
        },
        payload: diri_proto::grid::GridRowCodec::encode_rows(&rows)
            .map_err(|_| "Invalid capture cells")?,
        first_row: last.total_rows - rows.len() as i64,
        row_count: rows.len() as i64,
        total_rows: last.total_rows,
        live_start_row: last.live_start_row,
        cols: last.cols,
        content_seq: last.content_seq,
    })
}

/// OSC 52 carries standard base64; padding is optional in practice.
fn decode_clipboard(data: &str) -> Option<String> {
    use base64::Engine as _;
    use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
    const LENIENT: GeneralPurpose = GeneralPurpose::new(
        &base64::alphabet::STANDARD,
        GeneralPurposeConfig::new().with_decode_padding_mode(DecodePaddingMode::Indifferent),
    );
    let bytes = LENIENT.decode(data).ok()?;
    let text = String::from_utf8_lossy(&bytes).into_owned();
    (!text.is_empty()).then_some(text)
}

#[cfg(test)]
mod remote_find_capture_tests {
    use super::capture_remote_find_cells;
    use diri_proto::ReadScrollbackCellsResult;
    use diri_proto::grid::{GridCell, GridRowCodec, RowMetadata, TermColor, TermStyle};

    const COLS: usize = 200;
    const VISIBLE: i64 = 40;

    /// A Holder whose terminal has `total` rows; row `n` starts with the
    /// character for `n % 10`, so a capture can be checked row by row.
    struct Holder {
        total: i64,
        cols: usize,
        annotated: bool,
        reads: Vec<(i64, i64)>,
    }

    impl Holder {
        fn new(total: i64) -> Self {
            Self {
                total,
                cols: COLS,
                annotated: true,
                reads: Vec::new(),
            }
        }

        fn read(&mut self, first: i64, max: i64) -> Option<ReadScrollbackCellsResult> {
            assert!((0..=1024).contains(&max), "the Holder rejects larger reads");
            self.reads.push((first, max));
            let end = (first + max).min(self.total);
            let rows: Vec<Vec<GridCell>> = (first..end)
                .map(|row| {
                    let mut cells = vec![GridCell::BLANK; self.cols];
                    cells[0] = GridCell::new(
                        u32::from(b'0') + (row % 10) as u32,
                        TermColor::Default,
                        TermColor::Default,
                        TermStyle::empty(),
                    );
                    cells
                })
                .collect();
            Some(ReadScrollbackCellsResult {
                metadata: if self.annotated {
                    vec![RowMetadata::default(); rows.len()]
                } else {
                    Vec::new()
                },
                payload: GridRowCodec::encode_rows(&rows).unwrap(),
                first_row: first,
                row_count: rows.len() as i64,
                total_rows: self.total,
                live_start_row: self.total - VISIBLE,
                cols: self.cols as i64,
                content_seq: self.total as u64,
            })
        }
    }

    fn first_scalars(cells: &ReadScrollbackCellsResult) -> Vec<u32> {
        GridRowCodec::decode_rows(&cells.payload, cells.row_count as usize)
            .unwrap()
            .iter()
            .map(|row| row[0].scalar)
            .collect()
    }

    #[test]
    fn a_remote_capture_is_the_newest_rows_the_budget_allows_ending_at_the_screen() {
        let mut holder = Holder::new(5_000);
        let cells = capture_remote_find_cells(|first, max| holder.read(first, max)).unwrap();
        // 160_000 cells at 200 columns.
        assert_eq!(cells.row_count, 800);
        assert_eq!(cells.first_row, 4_200);
        assert_eq!(cells.first_row + cells.row_count, cells.total_rows);
        assert_eq!(cells.total_rows - cells.live_start_row, VISIBLE);
        assert_eq!(cells.metadata.len(), 800);
        let scalars = first_scalars(&cells);
        assert_eq!(scalars[0], u32::from(b'0'), "row 4200");
        assert_eq!(scalars[799], u32::from(b'9'), "row 4999");
        assert_eq!(holder.reads, [(0, 1), (4_200, 800)]);
    }

    #[test]
    fn a_narrow_terminal_is_read_in_chunks_the_holder_accepts() {
        let mut holder = Holder::new(9_000);
        holder.cols = 80;
        let cells = capture_remote_find_cells(|first, max| holder.read(first, max)).unwrap();
        assert_eq!(cells.row_count, 2_000);
        assert_eq!(holder.reads, [(0, 1), (7_000, 1_024), (8_024, 976)]);
    }

    #[test]
    fn a_short_history_is_captured_whole() {
        let mut holder = Holder::new(120);
        let cells = capture_remote_find_cells(|first, max| holder.read(first, max)).unwrap();
        assert_eq!((cells.first_row, cells.row_count), (0, 120));
    }

    #[test]
    fn output_that_arrives_between_reads_is_caught_up_and_the_oldest_rows_give_way() {
        let mut holder = Holder::new(5_000);
        let mut calls = 0;
        let cells = capture_remote_find_cells(|first, max| {
            calls += 1;
            if calls == 2 {
                holder.total += 30;
            }
            holder.read(first, max)
        })
        .unwrap();
        assert_eq!(cells.total_rows, 5_030);
        assert_eq!(cells.row_count, 800, "still within the budget");
        assert_eq!(cells.first_row, 4_230);
        assert_eq!(cells.first_row + cells.row_count, cells.total_rows);
        assert_eq!(first_scalars(&cells)[0], u32::from(b'0'), "row 4230");
    }

    #[test]
    fn a_terminal_that_outruns_the_capture_is_reported_instead_of_chased_forever() {
        let mut holder = Holder::new(5_000);
        let error = capture_remote_find_cells(|first, max| {
            holder.total += 2_000;
            holder.read(first, max)
        })
        .unwrap_err();
        assert!(error.contains("too fast"), "{error}");
        assert!(holder.reads.len() <= 17);
    }

    #[test]
    fn a_resize_in_the_middle_of_a_capture_fails_it() {
        let mut holder = Holder::new(9_000);
        holder.cols = 80;
        let mut calls = 0;
        let error = capture_remote_find_cells(|first, max| {
            calls += 1;
            if calls == 3 {
                holder.cols = 100;
            }
            holder.read(first, max)
        })
        .unwrap_err();
        assert!(error.contains("changed"), "{error}");
    }

    #[test]
    fn an_older_helper_without_row_metadata_still_captures() {
        let mut holder = Holder::new(500);
        holder.annotated = false;
        let cells = capture_remote_find_cells(|first, max| holder.read(first, max)).unwrap();
        assert_eq!(cells.row_count, 500);
        assert!(
            cells.metadata.is_empty(),
            "none at all, never a partial set"
        );
    }

    #[test]
    fn an_unreachable_holder_is_an_error_not_an_empty_capture() {
        assert!(capture_remote_find_cells(|_, _| None).is_err());
    }
}

/// Pins the failed remote owner while inspection runs outside Registry.
pub(crate) struct RemoteReconnect {
    shared: Arc<Shared>,
    client: Arc<RemoteSessionClient>,
}
impl RemoteReconnect {
    pub(crate) fn inspect(&self) -> std::io::Result<diri_proto::remote_pty::SessionInspection> {
        self.client
            .inspect_for_reconnect(self.shared.child_pid.load(Ordering::SeqCst))
    }
    pub(crate) fn matches(&self, session: &Session) -> bool {
        Arc::ptr_eq(&self.shared, &session.shared)
    }
}

/// A remote stop pins the original incarnation while the Registry stays usable.
pub(crate) struct RemoteStop {
    shared: Arc<Shared>,
    client: Arc<RemoteSessionClient>,
}

impl RemoteStop {
    pub(crate) fn stop(&self, grace: Duration) -> std::io::Result<Exit> {
        self.shared
            .terminate_requested
            .store(true, Ordering::SeqCst);
        // Preserve terminate's treatment of an already-ended session (its
        // Holder may also be gone). A failed stop of a live session must keep
        // the original tracked owner so another Agent cannot replace it.
        let exit = stop_remote(&self.shared, &self.client, grace);
        settle_terminate_request(&self.shared, &exit);
        let exit = exit?;
        self.shared.stop.store(true, Ordering::SeqCst);
        self.client.close();
        Ok(exit)
    }

    pub(crate) fn matches(&self, session: &Session) -> bool {
        Arc::ptr_eq(&self.shared, &session.shared)
    }
}

/// A failed stop leaves the session tracked and live, so a later exit is no
/// longer one Diri asked for: an outside kill must still read as an
/// interruption. The exception is a stop that timed out after its signals
/// were delivered (a Holder still escalating TERM to KILL, a child that has
/// not been reaped after SIGKILL): the exit that follows is this stop's, and
/// reading it as an outside kill would offer the stopped session back.
fn settle_terminate_request<T>(shared: &Shared, result: &std::io::Result<T>) {
    if let Err(error) = result
        && error.kind() != std::io::ErrorKind::TimedOut
    {
        shared.terminate_requested.store(false, Ordering::SeqCst);
    }
}

/// Whether the Agent pid this session bound is provably gone; `None` when no
/// pid was ever bound.
fn held_child_gone(shared: &Shared) -> Option<bool> {
    let pid = shared.child_pid.load(Ordering::SeqCst);
    if pid <= 0 {
        return None;
    }
    // SAFETY: signal 0 only probes; EPERM still means the pid exists.
    #[cfg(unix)]
    let gone = unsafe { libc::kill(pid, 0) } != 0
        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
    // No cheap pid probe here: fail closed.
    #[cfg(not(unix))]
    let gone = false;
    Some(gone)
}

/// Whether the pump may treat its Holder as gone. A probe that could not
/// tell ([`HolderLiveness::Unknown`]: `EMFILE`, a full backlog, a wedged
/// Holder) is no evidence of death by itself; only an Agent pid that is gone
/// too corroborates it, the case of a crashed Holder whose stale socket
/// refuses connections after its guard killed the Agent.
fn pump_holder_gone(liveness: HolderLiveness, shared: &Shared) -> bool {
    match liveness {
        HolderLiveness::Alive => false,
        HolderLiveness::Dead => true,
        HolderLiveness::Unknown(_) => held_child_gone(shared).unwrap_or(false),
    }
}

/// The exit of a held child whose Holder went away without an exit marker.
///
/// The follower records such a "markerless death" as `exited` with no
/// [`Exit`]: a kill-tree that takes the Holder session down can beat its own
/// marker to the log. No retry can ever produce that marker, so requiring one
/// would leave the session impossible to close. It is accepted as the kill
/// this termination asked for only when the Holder no longer answers and the
/// Agent's pid is gone too; an unreachable Holder over a live child still
/// fails closed.
fn accept_markerless_exit(shared: &Shared, client: &HolderClient) -> Option<Exit> {
    if !shared.exited.load(Ordering::SeqCst) || client.is_alive() {
        return None;
    }
    // Fail closed unless no pid was ever bound.
    if !held_child_gone(shared).unwrap_or(true) {
        return None;
    }
    let exit = Exit::Signal(diri_platform::signals::SIGKILL);
    *shared.exit.lock().expect("exit") = Some(exit);
    Some(exit)
}

/// Stops the Agent of a Holder that can never be reached again.
///
/// Something outside Diri can delete the Holder directory (`/tmp` cleanup
/// tools, a wiped `$TMPDIR`) while the Holder and its Agent keep running. The
/// follower then reads the missing socket as a markerless death, but the
/// Agent pid is still alive, so [`accept_markerless_exit`] fails closed and
/// the session can neither close nor resume. A briefly missing socket must
/// still fail closed, so this acts only when the socket AND the pid file are
/// both gone (no retry can ever reach that Holder) and the live pid is still
/// the exact process this Session bound at launch. It then stops that
/// process group the way the Holder's group guard would: TERM, then KILL.
#[cfg(unix)]
fn stop_stranded_child(shared: &Shared, client: &HolderClient, grace: Duration) -> Option<Exit> {
    if !shared.exited.load(Ordering::SeqCst) {
        return None;
    }
    let present = |path: &std::path::Path| {
        !std::fs::symlink_metadata(path)
            .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
    };
    if present(&client.socket_path) || present(&client.socket_path.with_extension("pid")) {
        return None;
    }
    let (expected, _) = *shared.holder_identity.get()?;
    if diri_pty::process_identity::observe(expected.pid()).ok()? != expected {
        return None;
    }
    let group = libc::pid_t::try_from(expected.pid()).ok()?;
    if group <= 1 {
        return None;
    }
    let gone = || held_child_gone(shared) == Some(true);
    for (signal, wait) in [
        (libc::SIGTERM, grace),
        (libc::SIGKILL, Duration::from_secs(1)),
    ] {
        // SAFETY: the group leader was just verified to be the bound child.
        unsafe { libc::killpg(group, signal) };
        let deadline = Instant::now() + wait;
        while !gone() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        if gone() {
            let exit = Exit::Signal(signal);
            *shared.exit.lock().expect("exit") = Some(exit);
            return Some(exit);
        }
    }
    None
}

#[cfg(not(unix))]
fn stop_stranded_child(_: &Shared, _: &HolderClient, _: Duration) -> Option<Exit> {
    None
}

/// The destructive stop channel revokes the prior controller. Its observed
/// exit must reach the projection even when that controller never saw ProcessExit.
/// TERM, a grace period, then the Helper `kill` that also ends the Holder.
fn stop_remote(
    shared: &Shared,
    client: &RemoteSessionClient,
    grace: Duration,
) -> std::io::Result<Exit> {
    shared.remote_stopping.store(true, Ordering::SeqCst);
    if !shared.exited.load(Ordering::SeqCst) {
        let _ = client.signal(diri_platform::signals::SIGTERM);
        let deadline = Instant::now() + grace;
        while Instant::now() < deadline && !shared.exited.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    let result = accept_remote_stop_result(shared, client.kill());
    if result.is_err() {
        // The session stays tracked and live: its Bridge failures count again.
        shared.remote_stopping.store(false, Ordering::SeqCst);
    }
    result
}

fn accept_remote_stop_result(
    shared: &Shared,
    result: std::io::Result<ProcessExit>,
) -> std::io::Result<Exit> {
    match result {
        Ok(exit) => {
            let local = match (exit.code, exit.signal) {
                (Some(code), None) => Exit::Code(code),
                (None, Some(signal)) if signal > 0 => Exit::Signal(signal),
                _ => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "stop returned ambiguous exit facts",
                    ));
                }
            };
            record_remote_exit(shared, exit);
            Ok(local)
        }
        Err(error) => shared.exit.lock().expect("exit").ok_or(error),
    }
}

/// Whether input may reach the PTY. One lock covers the gate and its queue,
/// so a writer's check-and-enqueue cannot interleave with a wake's drain.
#[derive(Debug, Default)]
enum InputGate {
    #[default]
    Open,
    /// The tree is (about to be) SIGSTOPped; input queues in arrival order.
    Frozen(Vec<u8>),
    /// A wake is flushing the queue; input arriving meanwhile queues behind it.
    Draining(Vec<u8>),
}

/// Deferred-launch state: the agent is not exec'd until its size is known
/// (named by the caller, or reported by the attaching client), so a TUI's
/// one-shot banner renders at the exact width (no post-spawn reflow). Ported
/// from the Swift daemon's `scheduleDebouncedLaunch`, without its debounce.
struct DeferredLaunch {
    state: Mutex<DeferredState>,
    cond: std::sync::Condvar,
}

/// What [`DeferredLaunch::finish_launch`] hands back: the input queued while
/// unlaunched, and a size proposed after the launch size was taken.
struct LaunchHandoff {
    queued_input: Vec<u8>,
    late_size: Option<(u16, u16)>,
}

struct DeferredState {
    /// The latest client-proposed size, if any arrived before launch.
    pending: Option<(u16, u16)>,
    /// When the launch fires: pushed back by each new size proposal.
    deadline: Instant,
    /// Input typed before the child exists, flushed right after exec.
    queued_input: Vec<u8>,
    launched: bool,
    cancelled: bool,
    /// The launch failed: there is no child and never will be, so input
    /// can no longer be accepted on its behalf.
    failed: bool,
}

/// Where [`DeferredLaunch::queue_input`] put the bytes.
#[derive(Debug, PartialEq)]
enum DeferredInput {
    /// Held for the post-exec flush.
    Queued,
    /// The child exists: write through.
    Launched,
    /// The launch failed; the bytes were not accepted.
    LaunchFailed,
}

impl DeferredLaunch {
    fn new() -> Self {
        Self {
            state: Mutex::new(DeferredState {
                pending: None,
                deadline: Instant::now() + LAUNCH_FALLBACK,
                queued_input: Vec::new(),
                launched: false,
                cancelled: false,
                failed: false,
            }),
            cond: std::sync::Condvar::new(),
        }
    }

    /// Records a client size while unlaunched and launches at it now. A
    /// size that arrives while the exec is in flight is handed back by
    /// [`Self::finish_launch`] and applied as an ordinary resize, which the
    /// child sees long before an agent paints its first frame (Claude Code
    /// boots for ~300 ms). The Swift daemon debounced 120 ms per proposal
    /// because AppKit's first layout was transient; the GPUI pane measures
    /// its laid-out viewport, so that wait only delayed every tab.
    /// False once launched: resize the PTY instead.
    fn propose_size(&self, cols: u16, rows: u16) -> bool {
        let mut state = self.state.lock().expect("deferred");
        if state.launched {
            return false;
        }
        state.pending = Some((cols, rows));
        state.deadline = Instant::now();
        self.cond.notify_all();
        true
    }

    /// Queues input while unlaunched; once launched the caller writes
    /// through, and after a failed launch the input is refused.
    fn queue_input(&self, bytes: &[u8]) -> DeferredInput {
        let mut state = self.state.lock().expect("deferred");
        if state.launched {
            return DeferredInput::Launched;
        }
        if state.failed {
            return DeferredInput::LaunchFailed;
        }
        state.queued_input.extend_from_slice(bytes);
        DeferredInput::Queued
    }

    /// Records a failed launch and hands back the input that was accepted
    /// for it and will now never be delivered.
    fn fail_launch(&self) -> Vec<u8> {
        let mut state = self.state.lock().expect("deferred");
        state.failed = true;
        std::mem::take(&mut state.queued_input)
    }

    /// Blocks until the debounce window closes and returns the launch size;
    /// `None` when the session was cancelled before ever launching.
    fn wait_for_launch_size(&self, fallback: (u16, u16)) -> Option<(u16, u16)> {
        let mut state = self.state.lock().expect("deferred");
        loop {
            if state.cancelled {
                return None;
            }
            let now = Instant::now();
            if now >= state.deadline {
                return Some(state.pending.unwrap_or(fallback));
            }
            let wait = state.deadline - now;
            state = self.cond.wait_timeout(state, wait).expect("deferred").0;
        }
    }

    /// Marks the launch complete, handing back input queued meanwhile and a
    /// size proposed after `chosen` was taken (to apply as a normal resize).
    /// `None` when a cancel raced the launch: the caller owns the cleanup of
    /// the child it just started.
    fn finish_launch(&self, chosen: (u16, u16)) -> Option<LaunchHandoff> {
        let mut state = self.state.lock().expect("deferred");
        if state.cancelled {
            return None;
        }
        state.launched = true;
        Some(LaunchHandoff {
            queued_input: std::mem::take(&mut state.queued_input),
            late_size: state.pending.filter(|pending| *pending != chosen),
        })
    }

    /// True when cancellation happened before launch — there is no child.
    fn cancel(&self) -> bool {
        let mut state = self.state.lock().expect("deferred");
        if state.launched {
            return false;
        }
        state.cancelled = true;
        self.cond.notify_all();
        true
    }
}

/// Where holders live and what binary hosts them. Present on a spec, it makes
/// the spawn holder-backed.
#[derive(Clone, Debug)]
pub struct HolderConfig {
    pub holders_dir: PathBuf,
    pub executable: PathBuf,
}

/// Everything needed to launch one structured command through an installed
/// remote Helper. Secrets stay in Engine memory and are never written into a
/// public [`diri_proto::SessionRecord`].
#[derive(Clone)]
pub struct RemoteSessionSpec {
    pub manager: Arc<RemoteManager>,
    pub helper: InstalledHelper,
    pub launch: LaunchRequest,
    pub host_id: String,
    pub binding_store: RemoteBindingStore,
}

#[derive(Clone)]
pub struct RemoteAdoptSpec {
    pub manager: Arc<RemoteManager>,
    pub helper: InstalledHelper,
    pub token: diri_proto::remote_pty::SessionToken,
    pub incarnation: String,
    pub binding_store: RemoteBindingStore,
    pub output_offset: u64,
}

struct RemoteLaunchCleanup {
    manager: Arc<RemoteManager>,
    helper: InstalledHelper,
    binding_store: RemoteBindingStore,
    selector: diri_proto::remote_pty::SessionSelector,
    armed: bool,
}

impl RemoteLaunchCleanup {
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for RemoteLaunchCleanup {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let _ = self.manager.kill(&self.helper, &self.selector);
        let _ = self.binding_store.remove(&self.selector.session_id);
    }
}

/// How to start a session.
pub struct SessionSpec {
    pub id: String,
    pub pty: PtySpec,
    /// Which manifest drives detection ("claude-code", "codex", …).
    pub manifest_id: String,
    pub authority: Authority,
    pub logs_dir: PathBuf,
    /// `Some` spawns through a holder so the child survives this process.
    pub holder: Option<HolderConfig>,
    /// Present for a remote Holder-backed session. It is mutually exclusive
    /// with the local `holder` transport.
    pub remote: Option<RemoteSessionSpec>,
    /// Defer the exec until a size is known (holder spawns only): the first
    /// client size or [`Session::launch_at`], so the agent's banner renders
    /// at the real viewport width.
    pub defer_launch: bool,
}

impl Session {
    /// Spawns the child and starts watching it — through a holder when the
    /// spec carries a [`HolderConfig`], directly otherwise.
    pub fn spawn(spec: SessionSpec, engine: Arc<ManifestEngine>) -> std::io::Result<Self> {
        let started = Instant::now();
        let id = spec.id.clone();
        let agent = spec.manifest_id.clone();
        let transport = match (&spec.remote, &spec.holder) {
            (Some(_), _) => "remote",
            (None, Some(_)) if spec.defer_launch => "held_deferred",
            (None, Some(_)) => "held",
            (None, None) => "direct",
        };
        let result = if spec.remote.is_some() {
            Self::spawn_remote(spec, engine)
        } else {
            match spec.holder.clone() {
                Some(holder) if spec.defer_launch => {
                    Self::spawn_held_deferred(spec, &holder, engine)
                }
                Some(holder) => Self::spawn_held(spec, &holder, engine),
                None => Self::spawn_direct(spec, engine),
            }
        };
        match &result {
            Ok(_) => diri_telemetry::event!(
                "session.launch",
                session = diri_telemetry::id(&id),
                agent = diri_telemetry::id(&agent),
                transport = transport,
                ms = started.elapsed(),
            ),
            Err(error) => diri_telemetry::incident!(
                "session.launch_failed",
                session = diri_telemetry::id(&id),
                agent = diri_telemetry::id(&agent),
                transport = transport,
                stage = "spawn",
                io = diri_telemetry::io_error(error),
                ms = started.elapsed(),
            ),
        }
        result
    }

    fn spawn_remote(mut spec: SessionSpec, engine: Arc<ManifestEngine>) -> std::io::Result<Self> {
        if spec.holder.is_some() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "a session cannot use local and remote Holders together",
            ));
        }
        let mut remote = spec.remote.take().expect("checked");
        // This Engine and its App encode keys with negotiated kitty flags
        // (`enhanced-keyboard-v1`), so a Holder that can is asked to let its
        // program negotiate them. Older Helpers are never sent the field.
        remote.launch.keyboard_enhancements =
            remote.helper.protocol.minor >= diri_proto::remote_pty::KITTY_KEYBOARD_PROTOCOL_MINOR;
        remote.launch.validate().map_err(std::io::Error::other)?;
        if remote.launch.session_id != spec.id {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "remote launch session id does not match SessionSpec",
            ));
        }
        let token = remote.launch.session_token.clone();
        let launched = remote.manager.launch(&remote.helper, &remote.launch)?;
        let mut cleanup = RemoteLaunchCleanup {
            manager: Arc::clone(&remote.manager),
            helper: remote.helper.clone(),
            binding_store: remote.binding_store.clone(),
            selector: diri_proto::remote_pty::SessionSelector {
                session_id: spec.id.clone(),
                session_token: token.clone(),
                expected_incarnation: Some(launched.session_incarnation.clone()),
            },
            armed: true,
        };
        if launched.session_id != spec.id {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "remote Helper launched the wrong session",
            ));
        }
        let binding = RemoteBinding {
            session_id: spec.id.clone(),
            host_id: remote.host_id,
            helper_build_id: remote.helper.build_id.clone(),
            protocol: remote.helper.protocol,
            session_token: token.clone(),
            session_incarnation: launched.session_incarnation.clone(),
            last_output_offset: 0,
        };
        remote.binding_store.save(&binding)?;
        let client = Arc::new(RemoteSessionClient::new(
            Arc::clone(&remote.manager),
            remote.helper,
            spec.id.clone(),
            token,
            launched.session_incarnation,
            remote.binding_store,
            0,
        )?);
        let log = OutputLog::writer(&spec.logs_dir, &spec.id)?;
        let shared = new_shared(&spec, log, &engine, true);
        shared.keyboard_known.store(false, Ordering::SeqCst);
        *shared.remote_grid.lock().expect("remote grid") = Some(RemoteGridState {
            reset_required: false,
            reset_staged: None,
            reset_committed: None,
            keyboard: RemoteKeyboardProjection {
                enhanced: client.enhanced_keyboard_protocol(),
                ..Default::default()
            },
            connection: diri_proto::RemoteConnection {
                state: diri_proto::RemoteConnectionState::Connecting,
                since: diri_proto::DateMillis::from(SystemTime::now()),
            },
            mirror: GridMirror::new(),
            revision: 0,
            pending: None,
        });

        let pump = {
            let shared = Arc::clone(&shared);
            let engine = Arc::clone(&engine);
            let client = Arc::clone(&client);
            let manifest_id = spec.manifest_id.clone();
            std::thread::Builder::new()
                .name(format!("diri-remote-session-{}", spec.id))
                .spawn(move || pump_remote(shared, engine, client, manifest_id))?
        };

        let session = Self {
            shared,
            transport: Transport::Remote(client),
            pump: Some(pump),
            manifest_id: spec.manifest_id,
            deferred: None,
        };
        cleanup.disarm();
        Ok(session)
    }

    /// Reattaches an Engine restarted after the Holder was launched. The
    /// owner-only binding provides the bearer and exact Helper build.
    pub fn adopt_remote(
        spec: SessionSpec,
        remote: RemoteAdoptSpec,
        engine: Arc<ManifestEngine>,
    ) -> std::io::Result<Self> {
        Self::adopt_remote_with_status(spec, remote, engine, None)
    }

    pub(crate) fn remote_reconnect_handle(&self) -> Option<RemoteReconnect> {
        let Transport::Remote(client) = &self.transport else {
            return None;
        };
        Some(RemoteReconnect {
            shared: Arc::clone(&self.shared),
            client: Arc::clone(client),
        })
    }

    pub(crate) fn restart_failed_remote(
        &mut self,
        engine: Arc<ManifestEngine>,
        inspected: diri_proto::remote_pty::RemoteProcessState,
    ) -> std::io::Result<(bool, bool)> {
        let Transport::Remote(client) = &self.transport else {
            return Err(std::io::Error::other("session has no remote transport"));
        };
        if self.shared.exited.load(Ordering::SeqCst) {
            return Ok((false, false));
        }
        if let RemoteProcessState::Exited { code, signal } = inspected {
            record_remote_exit(&self.shared, ProcessExit { code, signal });
            return Ok((false, false));
        }
        if self
            .view()
            .remote_connection
            .is_none_or(|connection| connection.state != diri_proto::RemoteConnectionState::Failed)
        {
            return Ok((false, false));
        }
        let RemoteProcessState::Running { pid } = inspected else {
            unreachable!()
        };
        let uncertain = client.uncertain_effect();
        let previous = self.pump.take();
        let shared = Arc::clone(&self.shared);
        let client = Arc::clone(client);
        let manifest_id = self.manifest_id.clone();
        set_remote_connection(
            &self.shared,
            diri_proto::RemoteConnectionState::Reconnecting,
        );
        let worker = std::thread::Builder::new()
            .name(format!("diri-remote-session-{}", self.shared.id))
            .spawn(move || {
                // Joining the old failed pump happens outside Registry; a log
                // flush cannot block other sessions or overlap another owner.
                if let Some(previous) = previous {
                    let _ = previous.join();
                }
                if shared.stop.load(Ordering::SeqCst) {
                    return;
                }
                if client.restart_failed(pid).is_err() {
                    mark_remote_transport_failed(&shared);
                    return;
                }
                // The reducer refused every signal since the failure; the
                // reconnected pump's snapshot must be able to move it again.
                shared.reducer.lock().expect("reducer").transport_restored();
                pump_remote(shared, engine, client, manifest_id);
            });
        match worker {
            Ok(worker) => {
                self.pump = Some(worker);
                Ok((true, uncertain))
            }
            Err(error) => {
                mark_remote_transport_failed(&self.shared);
                Err(error)
            }
        }
    }

    /// Reattaches a remote Holder while retaining the last canonical status.
    /// The incoming Full Snapshot still updates the reducer; seeding prevents
    /// an Engine/App restart from presenting an already-idle Agent as a fresh
    /// launch during startup grace.
    pub fn adopt_remote_with_status(
        spec: SessionSpec,
        remote: RemoteAdoptSpec,
        engine: Arc<ManifestEngine>,
        initial_status: Option<(SessionStatus, Option<NeedsInputDetail>)>,
    ) -> std::io::Result<Self> {
        let client = Arc::new(RemoteSessionClient::new(
            remote.manager,
            remote.helper,
            spec.id.clone(),
            remote.token,
            remote.incarnation,
            remote.binding_store,
            remote.output_offset,
        )?);
        let log = OutputLog::writer(&spec.logs_dir, &spec.id)?;
        let shared = new_shared(&spec, log, &engine, false);
        shared
            .remote_output_offset
            .store(remote.output_offset, Ordering::SeqCst);
        shared.keyboard_known.store(false, Ordering::SeqCst);
        *shared.remote_grid.lock().expect("remote grid") = Some(RemoteGridState {
            reset_required: false,
            reset_staged: None,
            reset_committed: None,
            keyboard: RemoteKeyboardProjection {
                enhanced: client.enhanced_keyboard_protocol(),
                ..Default::default()
            },
            connection: diri_proto::RemoteConnection {
                state: diri_proto::RemoteConnectionState::Connecting,
                since: diri_proto::DateMillis::from(SystemTime::now()),
            },
            mirror: GridMirror::new(),
            revision: 0,
            pending: None,
        });
        if let Some((status, needs_input)) = initial_status {
            seed_adopted_status(&shared, status, needs_input);
        }
        shared
            .reducer
            .lock()
            .expect("reducer")
            .finish_startup_grace(SystemTime::now());
        let pump = {
            let shared = Arc::clone(&shared);
            let engine = Arc::clone(&engine);
            let client = Arc::clone(&client);
            let manifest_id = spec.manifest_id.clone();
            std::thread::Builder::new()
                .name(format!("diri-remote-session-{}", spec.id))
                .spawn(move || pump_remote(shared, engine, client, manifest_id))?
        };
        Ok(Self {
            shared,
            transport: Transport::Remote(client),
            pump: Some(pump),
            manifest_id: spec.manifest_id,
            deferred: None,
        })
    }

    fn spawn_direct(spec: SessionSpec, engine: Arc<ManifestEngine>) -> std::io::Result<Self> {
        let pty = Pty::spawn(&spec.pty)?;
        let (cols, rows) = (spec.pty.cols, spec.pty.rows);
        let _ = pty.resize_with_pixels(cols, rows, launch_pixels(cols, rows));
        let log = OutputLog::writer(&spec.logs_dir, &spec.id)?;
        let shared = new_shared(&spec, log, &engine, true);
        shared.child_pid.store(pty.pid() as i32, Ordering::SeqCst);

        let reader = pty.reader()?;
        let pty = Arc::new(Mutex::new(pty));

        let pump = {
            let shared = Arc::clone(&shared);
            let engine = Arc::clone(&engine);
            let pty = Arc::clone(&pty);
            let manifest_id = spec.manifest_id.clone();
            std::thread::Builder::new()
                .name(format!("diri-session-{}", spec.id))
                .spawn(move || pump(shared, engine, pty, reader, manifest_id))?
        };

        Ok(Self {
            shared,
            transport: Transport::Direct(pty),
            pump: Some(pump),
            manifest_id: spec.manifest_id,
            deferred: None,
        })
    }

    /// Spawns through the holder manager, so the child outlives this process.
    fn spawn_held(
        spec: SessionSpec,
        holder: &HolderConfig,
        engine: Arc<ManifestEngine>,
    ) -> std::io::Result<Self> {
        let paths = HolderPaths::new(&holder.holders_dir, &spec.id);
        // Incarnation-boundary fallback for pre-epoch holders: everything
        // already in the log predates the child about to spawn.
        let pre_spawn_tail = {
            let mut log = OutputLog::reader_before_launch(&spec.logs_dir, &spec.id)?;
            log.refresh_from_disk();
            log.tail_offset()
        };
        let launch = HolderLaunchSpec {
            session_id: spec.id.clone(),
            socket_path: paths.socket().to_string_lossy().into_owned(),
            pid_file_path: paths.pid_file().to_string_lossy().into_owned(),
            log_file_path: spec
                .logs_dir
                .join(format!("{}.bin", spec.id))
                .to_string_lossy()
                .into_owned(),
            argv: spec.pty.argv.clone(),
            cwd: spec.pty.cwd.to_string_lossy().into_owned(),
            environment: spec.pty.env.iter().cloned().collect(),
            cols: spec.pty.cols.max(2),
            rows: spec.pty.rows.max(2),
            disk_capacity: holder_log_capacity(),
        };
        HolderLauncher::launch(&holder.executable, &paths, &launch).map_err(holder_io_error)?;

        let client = HolderClient::new(paths.socket());
        let (floor, stat) = wait_for_holder(&client, &spec.logs_dir, &spec.id, pre_spawn_tail)
            .map_err(holder_io_error)?;
        let _ = client.resize_with_pixels(
            launch.cols,
            launch.rows,
            launch_pixels(launch.cols, launch.rows),
        );
        Self::attach(spec, client, floor, engine, true, stat.as_ref())
    }

    /// Spawns through a holder, but not yet: the exec waits for a client
    /// size (the first proposal, or [`Session::launch_at`] when the size is
    /// already known; at most [`LAUNCH_FALLBACK`] without one), so the
    /// agent's one-shot banner renders at the real viewport width. Until
    /// then input queues and the session presents an empty screen at the
    /// estimated size.
    fn spawn_held_deferred(
        spec: SessionSpec,
        holder: &HolderConfig,
        engine: Arc<ManifestEngine>,
    ) -> std::io::Result<Self> {
        let paths = HolderPaths::new(&holder.holders_dir, &spec.id);
        let client = HolderClient::new(paths.socket());
        let log = OutputLog::reader_before_launch(&spec.logs_dir, &spec.id)?;
        let shared = new_shared(&spec, log, &engine, true);
        let deferred = Arc::new(DeferredLaunch::new());

        let pump = {
            let shared = Arc::clone(&shared);
            let engine = Arc::clone(&engine);
            let client = client.clone();
            let deferred = Arc::clone(&deferred);
            let holder = holder.clone();
            let manifest_id = spec.manifest_id.clone();
            let logs_dir = spec.logs_dir.clone();
            let id = spec.id.clone();
            let mut pty = spec.pty.clone();
            let return_to_shell = engine
                .manifest(&spec.manifest_id)
                .and_then(|manifest| manifest.agent.as_ref())
                .is_some_and(|agent| agent.return_to_login_shell);
            std::thread::Builder::new()
                .name(format!("diri-session-{}", spec.id))
                .spawn(move || {
                    let Some((cols, rows)) = deferred.wait_for_launch_size((pty.cols, pty.rows))
                    else {
                        return; // cancelled before ever launching
                    };
                    pty.cols = cols.max(2);
                    pty.rows = rows.max(2);
                    shared
                        .screen
                        .lock()
                        .expect("screen")
                        .resize(pty.cols as usize, pty.rows as usize);

                    let pre_spawn_tail = {
                        let mut log = shared.log.lock().expect("log");
                        log.refresh_from_disk();
                        log.tail_offset()
                    };
                    let launch = HolderLaunchSpec {
                        session_id: id.clone(),
                        socket_path: paths.socket().to_string_lossy().into_owned(),
                        pid_file_path: paths.pid_file().to_string_lossy().into_owned(),
                        log_file_path: logs_dir
                            .join(format!("{id}.bin"))
                            .to_string_lossy()
                            .into_owned(),
                        argv: pty.argv.clone(),
                        cwd: pty.cwd.to_string_lossy().into_owned(),
                        environment: pty.env.iter().cloned().collect(),
                        cols: pty.cols,
                        rows: pty.rows,
                        disk_capacity: holder_log_capacity(),
                    };
                    let exec_started = Instant::now();
                    *shared.exec_at.lock().expect("exec at") = Some(exec_started);
                    if let Err(error) = HolderLauncher::launch(&holder.executable, &paths, &launch)
                    {
                        mark_launch_failed(&shared, "holder_launch", &error);
                        report_lost_launch_input(
                            &shared,
                            "holder_launch",
                            &deferred.fail_launch(),
                            0,
                        );
                        return;
                    }
                    let (floor, stat) =
                        match wait_for_holder(&client, &logs_dir, &id, pre_spawn_tail) {
                            Ok(ready) => ready,
                            Err(error) => {
                                mark_launch_failed(&shared, "holder_wait", &error);
                                report_lost_launch_input(
                                    &shared,
                                    "holder_wait",
                                    &deferred.fail_launch(),
                                    0,
                                );
                                stop_late_holder(&shared, &client);
                                return;
                            }
                        };
                    diri_telemetry::debug_event!(
                        "session.exec",
                        session = diri_telemetry::id(&id),
                        defer_ms = shared
                            .launched_at
                            .map(|launched| exec_started.saturating_duration_since(launched)),
                        ms = exec_started.elapsed(),
                        cols = pty.cols,
                        rows = pty.rows,
                    );
                    // The launch spec carries no pixel size; an older Holder
                    // manager would not pass one on.
                    let _ = client.resize_with_pixels(
                        pty.cols,
                        pty.rows,
                        text_area_pixels(&shared, pty.cols, pty.rows),
                    );
                    if return_to_shell {
                        watch_early_return_to_shell(&shared, &client);
                    }
                    let stat = stat
                        .or_else(|| {
                            client
                                .stat()
                                .ok()
                                .filter(|stat| stat.epoch_offset == Some(floor))
                        })
                        // A child that exits within a millisecond is gone, Holder
                        // and socket with it, before the first stat lands. The
                        // Holder recorded what it forked at spawn.
                        .or_else(|| child_record_stat(&paths, floor));
                    if let Some(stat) = stat {
                        process_facts::capture_holder(&shared, &stat);
                    }
                    let Some(handoff) = deferred.finish_launch((cols, rows)) else {
                        // A terminate raced the launch and believes there is
                        // no child; there is one now, so it goes with us.
                        let _ = client.kill_tree();
                        return;
                    };
                    if !handoff.queued_input.is_empty()
                        && let Err(error) = client.write(&handoff.queued_input)
                    {
                        let delivered = match error {
                            crate::holder::HolderError::PartialWrite { written, .. } => written,
                            _ => 0,
                        };
                        report_lost_launch_input(
                            &shared,
                            "flush",
                            &handoff.queued_input,
                            delivered,
                        );
                    }
                    if let Some((cols, rows)) = handoff.late_size {
                        // A size proposed while the exec was in flight: apply
                        // as an ordinary resize now that the PTY exists.
                        let (cols, rows) = (cols.max(2), rows.max(2));
                        diri_telemetry::debug_event!(
                            "session.exec_resized",
                            session = diri_telemetry::id(&id),
                            cols = cols,
                            rows = rows,
                        );
                        let _ = client.resize_with_pixels(
                            cols,
                            rows,
                            text_area_pixels(&shared, cols, rows),
                        );
                        shared
                            .screen
                            .lock()
                            .expect("screen")
                            .resize(cols.max(2) as usize, rows.max(2) as usize);
                    }
                    pump_held(shared, engine, client, floor, manifest_id, true)
                })?
        };

        Ok(Self {
            shared,
            transport: Transport::Held(client),
            pump: Some(pump),
            manifest_id: spec.manifest_id,
            deferred: Some(deferred),
        })
    }

    /// Reconstitutes a live session owned by a holder a previous daemon
    /// spawned. The holder must already be alive; `stat` is its current view.
    pub fn adopt(
        spec: SessionSpec,
        holder: &HolderConfig,
        stat: &HolderStat,
        engine: Arc<ManifestEngine>,
    ) -> std::io::Result<Self> {
        Self::adopt_with_status(spec, holder, stat, engine, None)
    }

    /// Adopt, seeding the visible status from the persisted record: a fresh
    /// reducer starts at Starting, and without evidence (a hook, a screen
    /// change) an adopted idle Claude would sit "starting" forever — the
    /// restart would rewrite history the record already knows.
    pub fn adopt_with_status(
        spec: SessionSpec,
        holder: &HolderConfig,
        stat: &HolderStat,
        engine: Arc<ManifestEngine>,
        initial_status: Option<(SessionStatus, Option<NeedsInputDetail>)>,
    ) -> std::io::Result<Self> {
        let paths = HolderPaths::new(&holder.holders_dir, &spec.id);
        let client = HolderClient::new(paths.socket());
        // Exit markers below the adopted holder's epoch were written by prior
        // incarnations of this session id — never by this child. Markers at
        // or above it (including one written while no daemon ran) apply.
        let floor = stat.epoch_offset.unwrap_or(0);
        let mut spec = spec;
        if let (Some(cols), Some(rows)) = (stat.cols, stat.rows) {
            spec.pty.cols = cols;
            spec.pty.rows = rows;
        }
        let session = Self::attach(spec, client, floor, engine, false, Some(stat))?;
        if let Some((status, needs_input)) = initial_status {
            seed_adopted_status(&session.shared, status, needs_input);
        }
        Ok(session)
    }

    /// The held-transport core: a read-only log tail drives the screen and
    /// reducer; the holder socket carries input, resize, and kill.
    fn attach(
        spec: SessionSpec,
        client: HolderClient,
        exit_marker_floor: u64,
        engine: Arc<ManifestEngine>,
        fresh: bool,
        stat: Option<&HolderStat>,
    ) -> std::io::Result<Self> {
        let log = OutputLog::reader(&spec.logs_dir, &spec.id)?;
        let shared = new_shared(&spec, log, &engine, fresh);
        // Log progress can establish short-lived launch readiness before the
        // first stat succeeds. Preserve the existing one-time launch probe,
        // but never bind a later Holder epoch to that log boundary.
        let fallback = if stat.is_none() {
            client
                .stat()
                .ok()
                .filter(|stat| stat.epoch_offset == Some(exit_marker_floor))
                .or_else(|| {
                    spec.holder.as_ref().and_then(|holder| {
                        child_record_stat(
                            &HolderPaths::new(&holder.holders_dir, &spec.id),
                            exit_marker_floor,
                        )
                    })
                })
        } else {
            None
        };
        if let Some(stat) = stat.or(fallback.as_ref()) {
            process_facts::capture_holder(&shared, stat);
        }

        let pump = {
            let shared = Arc::clone(&shared);
            let engine = Arc::clone(&engine);
            let client = client.clone();
            let manifest_id = spec.manifest_id.clone();
            std::thread::Builder::new()
                .name(format!("diri-session-{}", spec.id))
                .spawn(move || {
                    pump_held(
                        shared,
                        engine,
                        client,
                        exit_marker_floor,
                        manifest_id,
                        fresh,
                    )
                })?
        };

        Ok(Self {
            shared,
            transport: Transport::Held(client),
            pump: Some(pump),
            manifest_id: spec.manifest_id,
            deferred: None,
        })
    }

    pub(crate) fn remote_stop(&self) -> Option<RemoteStop> {
        match &self.transport {
            Transport::Remote(client) => Some(RemoteStop {
                shared: Arc::clone(&self.shared),
                client: Arc::clone(client),
            }),
            _ => None,
        }
    }

    pub fn id(&self) -> &str {
        &self.shared.id
    }

    pub fn manifest_id(&self) -> &str {
        &self.manifest_id
    }

    pub fn view(&self) -> SessionView {
        let terminal_title = self.shared.title.lock().expect("title").clone();
        let prompt_title = self
            .shared
            .prompt_title
            .lock()
            .expect("prompt title")
            .clone();
        let (foreground_program, foreground_agent, terminal_cwd, foreground_ports) = {
            let foreground = self.shared.foreground.lock().expect("foreground");
            let agent = foreground.agent.map(|agent| match agent {
                ForegroundAgent::Manifest(index) => {
                    self.shared.known_agents[index].manifest_id.clone()
                }
                ForegroundAgent::Activity(id) => id.to_owned(),
            });
            (
                foreground.name.clone(),
                agent,
                foreground.cwd.clone(),
                foreground.ports.clone(),
            )
        };
        let (title, title_source) = if let Some(title) = prompt_title {
            (Some(title), Some(diri_proto::TitleSource::FirstPrompt))
        } else {
            (
                terminal_title.clone(),
                Some(diri_proto::TitleSource::TerminalTitle),
            )
        };
        let (attention_state, status_evidence) = {
            let reducer = self.shared.reducer.lock().expect("reducer");
            (
                reducer.attention_state().cloned(),
                reducer.evidence().cloned(),
            )
        };
        SessionView {
            remote_connection: self
                .shared
                .remote_grid
                .lock()
                .expect("remote grid")
                .as_ref()
                .map(|remote| remote.connection),
            attention_state,
            id: self.shared.id.clone(),
            terminal_title,
            foreground_program,
            foreground_agent,
            terminal_cwd,
            foreground_ports,
            terminal_progress: shown_progress(&self.shared),
            status: self.shared.status.lock().expect("status").clone(),
            status_evidence,
            needs_input: self.shared.needs_input.lock().expect("needs input").clone(),
            last_turn_completed_at: *self
                .shared
                .last_turn_completed_at
                .lock()
                .expect("last turn completed"),
            title,
            title_source,
            tail_offset: self.shared.log.lock().expect("log").tail_offset(),
            exited: self.shared.exited.load(Ordering::SeqCst),
            ran: *self.shared.ran.lock().expect("ran"),
        }
    }

    /// Monotonic counter that moves exactly when status, needs-input, or
    /// title change. Poll this before paying for [`Self::view`].
    pub fn take_notifications(&self) -> Vec<diri_terminal_state::TerminalNotification> {
        self.shared
            .screen
            .lock()
            .expect("screen")
            .take_notifications()
    }

    /// Whether a program rang the bell since the last call.
    pub fn take_bell(&self) -> bool {
        self.shared.bell.swap(false, Ordering::Acquire)
    }

    /// The newest OSC 52 clipboard write since the last call, decoded.
    pub fn take_clipboard(&self) -> Option<String> {
        let data = self
            .shared
            .screen
            .lock()
            .expect("screen")
            .take_clipboard()?;
        decode_clipboard(&data)
    }

    pub(crate) fn set_state_watcher(&self, watcher: &Arc<crate::events::StateWake>) {
        self.shared
            .state_watcher
            .get_or_init(|| Arc::clone(watcher));
    }

    pub fn state_version(&self) -> u64 {
        self.shared.state_version.load(Ordering::SeqCst)
    }

    /// The exit status the `returnToLoginShell` wrapper reported, if any.
    pub fn agent_exit(&self) -> Option<i32> {
        *self.shared.agent_exit.lock().expect("agent exit")
    }

    /// Which Agent this session is running: changes when the process is
    /// replaced (exit then resume, relaunch) and when a wrapped Agent quits
    /// back to its login shell. Stable across hibernation, which only
    /// pauses the same process.
    pub fn agent_life(&self) -> String {
        format!(
            "{}:{}",
            self.shared.life,
            self.shared.agent_exits.load(Ordering::SeqCst)
        )
    }

    /// Whether the wrapped agent exited since the last call, once.
    pub fn take_agent_ended(&self) -> bool {
        self.shared.agent_ended.swap(false, Ordering::SeqCst)
    }

    /// Whether the wrapped agent exited asking to be started again, once.
    pub fn take_relaunch_request(&self) -> bool {
        self.shared.relaunch_requested.swap(false, Ordering::SeqCst)
    }

    pub fn status(&self) -> SessionStatus {
        self.shared.status.lock().expect("status").clone()
    }

    /// Total bytes the child has ever written. The governor compares this
    /// across sweeps: a growing tail is a working session, whatever the
    /// status heuristics currently believe.
    pub fn output_tail(&self) -> u64 {
        self.shared.log.lock().expect("log").tail_offset()
    }

    /// Reads recorded output by absolute stream offset, for attach and replay.
    pub fn read_output(&self, from_offset: u64, max_bytes: usize) -> (u64, Vec<u8>) {
        self.shared
            .log
            .lock()
            .expect("log")
            .read(from_offset, max_bytes)
    }

    /// The visible screen, as detection sees it.
    pub fn screen_lines(&self) -> Vec<String> {
        self.shared.screen.lock().expect("screen").lines()
    }

    /// The screen as text for a reader (`session.read_screen`); see
    /// [`diri_terminal_state::HeadlessScreen::text_lines`].
    pub fn screen_text(&self, options: diri_terminal_state::TextOptions) -> Vec<String> {
        self.shared
            .screen
            .lock()
            .expect("screen")
            .text_lines(options)
    }

    /// The verified child birth and Holder epoch this Session was bound to
    /// at launch or adoption, if the Holder provided them. Local held
    /// sessions only; never refreshed from a later inspection.
    pub fn holder_run(&self) -> Option<(diri_proto::process::ProcessIdentity, u64)> {
        matches!(self.transport, Transport::Held(_))
            .then(|| self.shared.holder_identity.get().copied())
            .flatten()
    }

    /// Takes the final retained terminal of a genuinely exited held child.
    /// Returns it once; storage work must happen outside the Registry lock.
    pub(crate) fn take_completed_capture(&self) -> Option<CompletedCapture> {
        self.shared
            .completed
            .lock()
            .expect("completed capture")
            .take()
    }

    /// Reads the local emulator's title without using the conversation name.
    pub fn terminal_title(&self) -> std::io::Result<Option<String>> {
        if matches!(&self.transport, Transport::Remote(_)) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "Remote Helper snapshots do not provide current terminal titles",
            ));
        }
        Ok(self
            .shared
            .screen
            .lock()
            .expect("screen")
            .title()
            .map(str::to_owned))
    }

    /// The emulator's current geometry.
    /// URLs the screen has shown, for the artifacts inspector.
    pub fn artifacts(&self) -> Vec<diri_proto::SessionArtifact> {
        self.shared.artifacts.lock().expect("artifacts").clone()
    }

    /// The child's pid (0 before it is known), for tree enumeration.
    pub fn child_pid(&self) -> i32 {
        self.shared.child_pid.load(Ordering::SeqCst)
    }

    /// Output bytes a held pump has fed to the emulator so far, exit markers
    /// excluded. For benches and tests that prove every byte was parsed.
    #[doc(hidden)]
    pub fn parsed_output_bytes(&self) -> u64 {
        self.shared.held_parsed_bytes.load(Ordering::SeqCst)
    }

    /// Runs `inspect` on the local emulator under its lock. For benches and
    /// tests that compare the Engine's terminal with a reference parse.
    #[doc(hidden)]
    pub fn inspect_screen<R>(&self, inspect: impl FnOnce(&mut HeadlessScreen) -> R) -> R {
        inspect(&mut self.shared.screen.lock().expect("screen"))
    }

    /// The history a checkpoint exports, read the way the pump's checkpoint
    /// reads it (paged-out history through one open of the swap).
    pub fn export_history_payload(&self) -> (usize, Vec<u8>) {
        let _reading = self.shared.history_reading();
        self.shared.screen.lock().expect("screen").history_payload()
    }

    pub fn screen_size(&self) -> (usize, usize) {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
            && remote.mirror.sequence().is_some()
        {
            let (cols, rows) = remote.mirror.size();
            return (usize::from(cols), usize::from(rows));
        }
        self.shared.screen.lock().expect("screen").size()
    }

    /// A coherent full snapshot and change-generation baseline for a freshly
    /// attached sink. Sampling the generation on both sides closes the race
    /// where output lands between the seed and pump registration.
    pub(crate) fn attachment_seed(&self) -> AttachmentSeed {
        self.shared.note_hot();
        self.preview_seed()
    }

    /// Observe the current mirror without changing activity or process state.
    pub(crate) fn preview_seed(&self) -> AttachmentSeed {
        let wake = self.shared.grid_wake.clone();
        loop {
            let wake_generation = wake.generation();
            let sampled = {
                let remote = self.shared.remote_grid.lock().expect("remote grid");
                remote.as_ref().and_then(|remote| {
                    let grid = remote.mirror.full_update()?;
                    let (cols, rows) = remote.mirror.size();
                    let (cursor_col, cursor_row, cursor_visible) = remote.mirror.cursor();
                    let (alt_screen, bracketed_paste, mouse) = remote.mirror.modes();
                    Some((
                        grid,
                        (alt_screen, bracketed_paste, mouse),
                        GridSignature {
                            reset_generation: remote
                                .reset_committed
                                .as_ref()
                                .map_or(0, |state| state.generation),
                            keyboard: remote.keyboard.committed,
                            content_seq: remote.revision,
                            size: (usize::from(cols), usize::from(rows)),
                            cursor: (cursor_col, cursor_row, cursor_visible),
                            alt_screen,
                            mouse,
                        },
                    ))
                })
            }
            .unwrap_or_else(|| {
                let screen = self.shared.screen.lock().expect("screen");
                // Set under the screen lock, so the publication that next
                // takes it cannot have diffed these rows already.
                if screen.has_unpublished_rows() {
                    self.shared
                        .full_publication_due
                        .store(true, Ordering::SeqCst);
                }
                (
                    screen.full_snapshot(),
                    (
                        screen.is_alt_screen(),
                        screen.bracketed_paste(),
                        screen.mouse_modes(),
                    ),
                    GridSignature {
                        reset_generation: self.shared.reset_generation.load(Ordering::SeqCst),
                        keyboard: self
                            .shared
                            .keyboard_known
                            .load(Ordering::SeqCst)
                            .then(|| screen.input_keyboard_state())
                            .flatten(),
                        content_seq: screen.content_seq(),
                        size: screen.size(),
                        cursor: screen.cursor(),
                        alt_screen: screen.is_alt_screen(),
                        mouse: screen.mouse_modes(),
                    },
                )
            });
            if wake.generation() == wake_generation {
                return AttachmentSeed {
                    grid: sampled.0,
                    modes: sampled.1,
                    secret_input: self.secret_input(),
                    signature: sampled.2,
                    wake,
                    wake_generation,
                };
            }
        }
    }

    /// The next grid diff after a [`GridWake`] notification, if anything
    /// observable changed since `signature`.
    pub fn grid_update_if_changed(
        &self,
        signature: &mut GridSignature,
    ) -> Option<diri_proto::grid::GridUpdate> {
        self.terminal_publication(signature).grid
    }

    /// Capture grid and input modes under the same terminal/mirror lock.
    pub(crate) fn terminal_publication(
        &self,
        signature: &mut GridSignature,
    ) -> TerminalPublication {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_mut()
            && remote.mirror.sequence().is_some()
        {
            let (cols, rows) = remote.mirror.size();
            let modes = remote.mirror.modes();
            let current = GridSignature {
                reset_generation: remote
                    .reset_committed
                    .as_ref()
                    .map_or(0, |state| state.generation),
                keyboard: remote.keyboard.committed,
                content_seq: remote.revision,
                size: (usize::from(cols), usize::from(rows)),
                cursor: remote.mirror.cursor(),
                alt_screen: modes.0,
                mouse: modes.2,
            };
            // Input modes alone (cleared on a transport drop, restored by the
            // next seed) leave this consumer's grid as it is: the modes are
            // published separately, and repainting every row would clear a
            // selection over cells that did not change.
            let content = GridSignature {
                keyboard: signature.keyboard,
                ..current
            };
            let grid = if content == *signature {
                *signature = current;
                None
            } else {
                let reset_changed = signature.reset_generation != current.reset_generation;
                *signature = current;
                if reset_changed {
                    remote.pending = None;
                    remote.mirror.full_update()
                } else {
                    remote
                        .pending
                        .take()
                        .or_else(|| remote.mirror.full_update())
                }
            };
            return TerminalPublication {
                grid,
                modes,
                keyboard: current.keyboard,
                // A remote Holder does not report termios yet.
                secret_input: false,
            };
        }
        let mut screen = self.shared.screen.lock().expect("screen");
        let modes = (
            screen.is_alt_screen(),
            screen.bracketed_paste(),
            screen.mouse_modes(),
        );
        let current = GridSignature {
            reset_generation: self.shared.reset_generation.load(Ordering::SeqCst),
            keyboard: self
                .shared
                .keyboard_known
                .load(Ordering::SeqCst)
                .then(|| screen.input_keyboard_state())
                .flatten(),
            content_seq: screen.content_seq(),
            size: screen.size(),
            cursor: screen.cursor(),
            alt_screen: modes.0,
            mouse: modes.2,
        };
        // Mid-erase, the screen is not a frame. The signature stays put, so
        // the pump's publication when the redraw lands sends it.
        let grid = if current == *signature || self.shared.awaiting_redraw.load(Ordering::SeqCst) {
            None
        } else {
            *signature = current;
            let full = self
                .shared
                .full_publication_due
                .swap(false, Ordering::SeqCst);
            Some(screen.grid_update(full))
        };
        drop(screen);
        TerminalPublication {
            grid,
            modes,
            keyboard: current.keyboard,
            secret_input: self.secret_input(),
        }
    }

    /// Whether the child is reading a secret from a line prompt with echo
    /// off, as last sampled from the PTY owner. Always `false` for a remote
    /// session and for a child that has exited.
    pub fn secret_input(&self) -> bool {
        self.shared.secret_input.load(Ordering::SeqCst)
            && !self.shared.exited.load(Ordering::SeqCst)
    }

    /// Asks the PTY owner now, for a caller about to record typed input. The
    /// pump's samples trail the child by up to a tick, which is fine for a
    /// lock icon and not for deciding whether a keystroke may be remembered.
    fn refresh_secret_input(&self) -> bool {
        match &self.transport {
            Transport::Direct(pty) => {
                let reading = pty.lock().expect("pty").secret_input();
                record_secret_input(&self.shared, reading)
            }
            Transport::Held(client) => {
                if !secret_input_plausible(&self.shared) {
                    return record_secret_input(&self.shared, false);
                }
                match client.stat() {
                    Ok(stat) => record_secret_input(&self.shared, stat.secret_input == Some(true)),
                    Err(_) => self.secret_input(),
                }
            }
            Transport::Remote(_) => false,
        }
    }

    pub(crate) fn grid_wake(&self) -> GridWake {
        self.shared.grid_wake.clone()
    }

    /// Whether the child has bracketed-paste mode on — the "composer is
    /// alive" tell that gates initial-prompt injection.
    pub fn bracketed_paste(&self) -> bool {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
            && remote.mirror.sequence().is_some()
        {
            return remote.mirror.modes().1;
        }
        self.shared.screen.lock().expect("screen").bracketed_paste()
    }

    /// Unknown for old remote Holders until a negotiated, matching publication.
    pub fn keyboard_state(&self) -> Option<diri_proto::terminal_input::KeyboardState> {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
        {
            if remote.keyboard.enhanced
                && remote.connection.state != diri_proto::RemoteConnectionState::Connected
            {
                return None;
            }
            return remote.keyboard.committed;
        }
        self.shared
            .keyboard_known
            .load(Ordering::SeqCst)
            .then(|| {
                self.shared
                    .screen
                    .lock()
                    .expect("screen")
                    .input_keyboard_state()
            })
            .flatten()
    }

    fn enhanced_keyboard_owner(&self) -> bool {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
        {
            return remote.keyboard.enhanced;
        }
        self.shared
            .screen
            .lock()
            .expect("screen")
            .keyboard_enhancements_enabled()
    }

    pub(crate) fn allows_keyboard_controller(&self, capable: bool) -> bool {
        capable
            || match self.keyboard_state() {
                Some(state) => !state.requires_enhanced_controller(),
                None => !self.enhanced_keyboard_owner(),
            }
    }

    pub(crate) fn accepts_keyboard_input(&self, capable: bool) -> bool {
        match self.keyboard_state() {
            Some(state) => capable || !state.requires_enhanced_controller(),
            None => !self.enhanced_keyboard_owner(),
        }
    }

    /// Current alternate-screen, bracketed-paste, and granular mouse modes.
    pub fn modes(&self) -> (bool, bool, MouseModes) {
        if let Some(remote) = self
            .shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
            && remote.mirror.sequence().is_some()
        {
            return remote.mirror.modes();
        }
        let screen = self.shared.screen.lock().expect("screen");
        (
            screen.is_alt_screen(),
            screen.bracketed_paste(),
            screen.mouse_modes(),
        )
    }

    /// A wheel event from an attached client: forwarded to the child when it
    /// asked for mouse reporting, otherwise ignored (the client scrolls its
    /// own scrollback).
    pub fn scroll(&self, up: bool, lines: usize, col: usize, row: usize) -> std::io::Result<()> {
        if let Transport::Remote(client) = &self.transport {
            return client.scroll(
                u8::from(!up),
                u16::try_from(lines).unwrap_or(u16::MAX),
                u16::try_from(col).unwrap_or(u16::MAX),
                u16::try_from(row).unwrap_or(u16::MAX),
            );
        }
        let bytes = self
            .shared
            .screen
            .lock()
            .expect("screen")
            .mouse_wheel(up, lines, col, row);
        if bytes.is_empty() {
            return Ok(());
        }
        // A wheel is not a keystroke and must not look like user typing to
        // the status reducer, but the program's redraw in answer to it is
        // interactive output: publish it at once like a click's.
        self.write_mouse(&bytes)
    }

    pub fn read_scrollback(&self) -> diri_proto::ReadScrollbackResult {
        self.shared.screen.lock().expect("screen").scrollback()
    }

    pub fn read_scrollback_cells(
        &self,
        first_row: i64,
        max_rows: i64,
    ) -> diri_proto::ReadScrollbackCellsResult {
        self.scrollback_reader().read(first_row, max_rows)
    }

    pub(crate) fn scrollback_reader(&self) -> ScrollbackReader {
        ScrollbackReader {
            shared: Arc::clone(&self.shared),
            remote: match &self.transport {
                Transport::Remote(client) => Some(Arc::clone(client)),
                _ => None,
            },
        }
    }

    /// Bytes accepted before a deferred launch that never reached the
    /// child; see [`Shared::lost_launch_input`].
    pub fn lost_launch_input(&self) -> u64 {
        self.shared.lost_launch_input.load(Ordering::SeqCst)
    }

    /// Marks the session hibernated (input queues) or awake. On wake, the
    /// queued input flushes in order — right after the caller's SIGCONT, as
    /// the Swift daemon's wake() did.
    ///
    /// Close the gate before SIGSTOP. Input arriving while the queue drains
    /// queues behind it, and the gate opens only once the queue is empty, so
    /// queued input always reaches the PTY first and in order.
    pub fn set_hibernated(&self, hibernated: bool) -> std::io::Result<()> {
        let gate = || self.shared.input_gate.lock().expect("input gate");
        if hibernated {
            let mut gate = gate();
            *gate = match std::mem::take(&mut *gate) {
                InputGate::Open => InputGate::Frozen(Vec::new()),
                // A drain in flight stops at its next chunk.
                InputGate::Frozen(queued) | InputGate::Draining(queued) => {
                    InputGate::Frozen(queued)
                }
            };
            return Ok(());
        }
        let mut chunk = {
            let mut gate = gate();
            match &mut *gate {
                // Awake already, or another wake owns the drain.
                InputGate::Open | InputGate::Draining(_) => return Ok(()),
                InputGate::Frozen(queued) => {
                    let chunk = std::mem::take(queued);
                    *gate = InputGate::Draining(Vec::new());
                    chunk
                }
            }
        };
        loop {
            if !chunk.is_empty()
                && let Err(error) = self.write_ungated(&chunk)
            {
                // Nothing can flush a queue behind a broken transport; input
                // from now on reports the failure itself.
                *gate() = InputGate::Open;
                return Err(error);
            }
            let mut gate = gate();
            match &mut *gate {
                InputGate::Draining(queued) if queued.is_empty() => {
                    *gate = InputGate::Open;
                    return Ok(());
                }
                InputGate::Draining(queued) => chunk = std::mem::take(queued),
                // Frozen again mid-drain: the rest waits for the next wake.
                InputGate::Frozen(_) | InputGate::Open => return Ok(()),
            }
        }
    }

    /// Writes past the input gate, still honouring a deferred launch's
    /// queue, which comes first in [`Self::write_raw_kind`] too.
    fn write_ungated(&self, bytes: &[u8]) -> std::io::Result<()> {
        if let Some(deferred) = &self.deferred {
            match deferred.queue_input(bytes) {
                DeferredInput::Queued => return Ok(()),
                DeferredInput::LaunchFailed => return Err(launch_failed_input(bytes)),
                DeferredInput::Launched => {}
            }
        }
        self.write_transport(bytes, false)
    }

    /// Queues `bytes` behind a closed gate. Returns false when the caller
    /// writes them to the PTY itself.
    fn queue_if_gated(&self, bytes: &[u8]) -> bool {
        match &mut *self.shared.input_gate.lock().expect("input gate") {
            InputGate::Open => false,
            InputGate::Frozen(queued) | InputGate::Draining(queued) => {
                queued.extend_from_slice(bytes);
                true
            }
        }
    }

    /// The agent reported its own end (Claude's `SessionEnd` hook). A moment
    /// later, when it has had the chance to restore the terminal, check
    /// whether it really left its login shell behind and with which modes.
    /// `SessionEnd` also fires on `/clear`, which is why the foreground is
    /// asked rather than assumed.
    pub fn note_agent_ended(&self) {
        if !diri_telemetry::is_enabled() {
            return;
        }
        let Transport::Held(client) = &self.transport else {
            return;
        };
        let shared = Arc::clone(&self.shared);
        let client = client.clone();
        let _ = std::thread::Builder::new()
            .name("diri-agent-end-probe".into())
            .spawn(move || {
                std::thread::sleep(Duration::from_secs(2));
                if shared.stop.load(Ordering::SeqCst) || shared.exited.load(Ordering::SeqCst) {
                    return;
                }
                if agent_returned_to_shell(&client) == Some(true) {
                    record_returned_to_shell(&shared, false, "session_end_hook");
                }
            });
    }

    /// Expedite the normal encrypted history page-out once this pump parks.
    /// The pump keeps draining a streaming child before doing any cold work.
    pub fn request_idle_history_page_out(&self) {
        if self.is_held() && crate::history_swap::page_out_idle().is_some() {
            self.shared
                .page_out_requested
                .store(true, Ordering::Release);
            self.shared.pump_wake.ring();
        }
    }

    /// Whether a local Holder owns this session's PTY.
    pub fn is_held(&self) -> bool {
        matches!(self.transport, Transport::Held(_))
    }

    pub fn is_hibernated(&self) -> bool {
        matches!(
            *self.shared.input_gate.lock().expect("input gate"),
            InputGate::Frozen(_)
        )
    }

    /// Signals the whole child tree. For held sessions the holder walks the
    /// tree with pid-identity checks; a direct session signals its group.
    /// Returns the (pid, start-time) samples the holder observed, when held.
    pub fn signal_tree(&self, signal: i32) -> std::io::Result<Vec<(i32, i64)>> {
        match &self.transport {
            Transport::Direct(pty) => {
                pty.lock().expect("pty").kill_group(signal)?;
                Ok(Vec::new())
            }
            Transport::Held(client) => Ok(client
                .signal(signal)
                .map_err(holder_io_error)?
                .into_iter()
                .map(|sample| (sample.pid, sample.start_sec))
                .collect()),
            Transport::Remote(client) => {
                client.signal(signal)?;
                Ok(Vec::new())
            }
        }
    }

    fn write_raw(&self, bytes: &[u8]) -> std::io::Result<()> {
        self.write_raw_kind(bytes, false)
    }

    fn write_raw_kind(&self, bytes: &[u8], mouse: bool) -> std::io::Result<()> {
        // Before the deferred exec there is no PTY: queue for the launch
        // flush, exactly like the Swift daemon's `queuedLaunchInput`.
        if let Some(deferred) = &self.deferred {
            match deferred.queue_input(bytes) {
                DeferredInput::Queued => return Ok(()),
                DeferredInput::LaunchFailed => return Err(launch_failed_input(bytes)),
                DeferredInput::Launched => {}
            }
        }
        if self.queue_if_gated(bytes) {
            return Ok(());
        }
        self.write_transport(bytes, mouse)
    }

    fn write_transport(&self, bytes: &[u8], mouse: bool) -> std::io::Result<()> {
        match &self.transport {
            Transport::Direct(pty) => {
                use std::io::Write;
                let mut writer = pty.lock().expect("pty").writer()?;
                writer.write_all(bytes)?;
                writer.flush()
            }
            Transport::Held(client) => client.write(bytes).map_err(holder_io_error),
            Transport::Remote(client) if mouse => client.write_mouse(bytes),
            Transport::Remote(client) => client.write(bytes),
        }
    }

    /// Sends a pre-encoded terminal mouse report without presenting it to the
    /// prompt/status reducers as typed text.
    pub fn write_mouse(&self, bytes: &[u8]) -> std::io::Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        self.shared.note_hot();
        self.shared.grid_wake.prioritize_interactive_changes();
        self.shared.request_echo(bytes);
        self.write_raw_kind(bytes, true)
    }

    /// Sends text the way a user would.
    ///
    /// Non-submitting input goes through raw — pickers and permission dialogs
    /// read the literal keypress. A submitted prompt is framed as a bracketed
    /// paste when the child has that mode on (so embedded newlines don't
    /// submit the composer early), and the Enter is a SEPARATE write after a
    /// short settle — never riding the same buffer, where a truncated paste
    /// also loses or misfires it. Ported from `AgentSession.sendText`.
    pub fn send_text(&self, text: &str, submit: bool) -> std::io::Result<()> {
        if !submit {
            return self.write_input(text.as_bytes());
        }
        self.paste_text(text)?;
        std::thread::sleep(PASTE_SUBMIT_GAP);
        self.submit_input()
    }

    /// Types `text` into the composer WITHOUT submitting it, framed as a
    /// bracketed paste when the child has that mode on. Separated from
    /// [`Self::send_text`] so a caller that cannot see the composer — the
    /// initial-prompt injector — can watch the text echo back before it
    /// commits to an Enter it can never take back.
    ///
    /// Titling happens here rather than at submit, so a prompt the injector
    /// types names its session the same way one the user types does. It is
    /// idempotent; delivery itself must never be replayed based on screen echo.
    ///
    /// Bracketed text is sanitized first so it cannot embed its own
    /// end-of-paste marker (#275).
    pub fn paste_text(&self, text: &str) -> std::io::Result<()> {
        if !self.accepts_keyboard_input(true) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                InputModesUnavailable,
            ));
        }
        // Text answering a password prompt must not become the session's name.
        if self.manifest_id != "shell" && !self.refresh_secret_input() {
            self.capture_prompt_title(text);
        }
        let framed = if self.bracketed_paste() {
            format!("\x1b[200~{}\x1b[201~", sanitize_paste_text(text))
        } else {
            text.to_owned()
        };
        self.write_input(framed.as_bytes())
    }

    /// The Enter that submits whatever is in the composer.
    pub fn submit_input(&self) -> std::io::Result<()> {
        self.write_input(b"\r")
    }

    /// Sends bytes to the child, as if typed.
    pub fn write_input(&self, bytes: &[u8]) -> std::io::Result<()> {
        if !self.accepts_keyboard_input(true) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                InputModesUnavailable,
            ));
        }
        if self.shared.exited.load(Ordering::SeqCst) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "session has exited",
            ));
        }
        // Input means someone is interacting: keep the pump on its fast tick
        // so the echo renders promptly.
        self.shared.note_hot();
        if !bytes.is_empty() {
            // Let the attachment pump interrupt a background coalescing wait
            // instead of making typed input cross an 8 ms frame boundary.
            self.shared.grid_wake.prioritize_interactive_changes();
            self.shared.grid_wake.note_input_for_telemetry();
            self.shared.request_echo(bytes);
        }
        self.observe_prompt_input(bytes);
        // Typed before the deferred exec: queue for the launch flush, and
        // still count as a keystroke for the reducer.
        if let Some(deferred) = &self.deferred {
            match deferred.queue_input(bytes) {
                DeferredInput::Queued => {
                    self.feed_signal(StatusSignal::UserKeystroke);
                    return Ok(());
                }
                DeferredInput::LaunchFailed => return Err(launch_failed_input(bytes)),
                DeferredInput::Launched => {}
            }
        }
        if self.queue_if_gated(bytes) {
            // Never write into a stopped tree's PTY (nobody drains the slave;
            // the buffer fills and writes wedge) — queue for the wake flush.
            self.feed_signal(StatusSignal::UserKeystroke);
            return Ok(());
        }
        match &self.transport {
            Transport::Direct(pty) => {
                use std::io::Write;
                let mut writer = pty.lock().expect("pty").writer()?;
                writer.write_all(bytes)?;
                writer.flush()?;
            }
            Transport::Held(client) => client.write(bytes).map_err(holder_io_error)?,
            Transport::Remote(client) => client.write(bytes)?,
        }
        trace_hop!(InputWritten);
        // Match complete key packets: an arrow key or bracketed paste also
        // contains ESC/newlines, but neither proves a submitted response.
        let submits = matches!(
            bytes,
            b"\r" | b"\n" | b"\r\n" | b"\x03" | b"\x1b" | b"y" | b"n"
        );
        if self.manifest_id == "shell" && bytes.iter().any(|byte| matches!(byte, b'\r' | b'\n')) {
            self.shared
                .screen
                .lock()
                .expect("screen")
                .shell_line_submitted();
        }
        self.feed_signal(if submits {
            StatusSignal::UserSubmission
        } else {
            StatusSignal::UserKeystroke
        });
        self.sample_pty_facts();
        Ok(())
    }

    fn sample_pty_facts(&self) {
        match &self.transport {
            Transport::Direct(pty) => {
                let (child_pid, pgid, reading_secret) = {
                    let pty = pty.lock().expect("pty");
                    (pty.pid() as i32, pty.foreground_pgid(), pty.secret_input())
                };
                apply_foreground_sample(
                    &self.shared,
                    &self.manifest_id,
                    child_pid,
                    pgid,
                    SampleHost::Local,
                );
                record_secret_input(&self.shared, reading_secret);
                probe_direct_line_wait(&self.shared, pty);
            }
            Transport::Held(client) => {
                sample_held_pty_facts(&self.shared, client, &self.manifest_id);
            }
            Transport::Remote(_) => {}
        }
    }

    fn observe_prompt_input(&self, bytes: &[u8]) {
        if self.manifest_id == "shell"
            || self
                .shared
                .prompt_title
                .lock()
                .expect("prompt title")
                .is_some()
        {
            return;
        }
        if self.refresh_secret_input() {
            // A password is not a conversation name either, and nothing typed
            // before the prompt may be joined to what is typed after it.
            self.shared
                .prompt_input
                .lock()
                .expect("prompt input")
                .draft
                .clear();
            return;
        }
        if !matches!(
            *self.shared.status.lock().expect("status"),
            SessionStatus::Starting | SessionStatus::Idle | SessionStatus::Working
        ) {
            // Dialog responses are not conversation names. Drop any partial
            // composer draft too, so it cannot leak across a permission flow.
            self.shared
                .prompt_input
                .lock()
                .expect("prompt input")
                .draft
                .clear();
            return;
        }
        // Screen classification trails input: Codex can accept its first
        // prompt while we still report Starting, or repaint Working before
        // the submit arrives. Neither state should discard composer text.
        let prompt = self
            .shared
            .prompt_input
            .lock()
            .expect("prompt input")
            .observe(bytes);
        if let Some(prompt) = prompt {
            self.capture_prompt_title(&prompt);
        }
    }

    fn capture_prompt_title(&self, prompt: &str) {
        if self.manifest_id == "shell" {
            return;
        }
        let title = crate::hooks::title_from_prompt(prompt);
        if title.is_empty() {
            return;
        }
        let mut current = self.shared.prompt_title.lock().expect("prompt title");
        if current.is_none() {
            *current = Some(title);
            drop(current);
            self.shared.bump_state_version();
        }
    }

    /// Resets the emulator without touching the child: the PTY, process and
    /// session identity stay, the screen, history, modes and title go. Remote
    /// sessions ask their Holder; held local sessions queue the reset for
    /// their pump, which applies it between log chunks and persists a
    /// checkpoint at that exact offset so an Engine restart replays only
    /// bytes after the boundary. Acceptance means queued, not applied.
    pub fn reset_terminal(&self) -> std::io::Result<()> {
        if self.shared.exited.load(Ordering::SeqCst) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::NotConnected,
                "session has exited",
            ));
        }
        match &self.transport {
            Transport::Remote(client) => client.reset_terminal(),
            Transport::Held(_) => {
                if self.pump.is_none() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::NotConnected,
                        "session has no terminal owner to apply a reset",
                    ));
                }
                self.shared.reset_requested.store(true, Ordering::SeqCst);
                // A reset is a user touch: keep the pump on its fast tick so
                // the request is applied within it even for an idle session.
                self.shared.note_hot();
                Ok(())
            }
            Transport::Direct(_) => Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "direct PTY sessions do not support an emulator reset",
            )),
        }
    }

    /// Clear Screen and Scrollback: drops history and every row above the
    /// cursor's line, keeping that line (a shell prompt and what was typed
    /// at it) at the top. The child is not told. Returns `Ok(false)` when
    /// the alternate screen is showing, which a full-screen program owns and
    /// is left alone. Held local sessions queue it for the pump like a reset
    /// so the checkpoint at that offset makes it survive an Engine restart.
    /// Remote sessions ask a Holder that negotiated `terminal-clear-v1`; it
    /// answers with a reset boundary and a full grid. Acceptance means
    /// queued, not applied.
    pub fn clear_scrollback(&self) -> std::io::Result<bool> {
        if self.shared.exited.load(Ordering::SeqCst) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::NotConnected,
                "session has exited",
            ));
        }
        match &self.transport {
            Transport::Held(_) => {
                if self.pump.is_none() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::NotConnected,
                        "session has no terminal owner to apply a clear",
                    ));
                }
                if self.shared.screen.lock().expect("screen").is_alt_screen() {
                    return Ok(false);
                }
                self.shared.clear_requested.store(true, Ordering::SeqCst);
                self.shared.note_hot();
                Ok(true)
            }
            Transport::Remote(client) => {
                if !client.supports_terminal_clear() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Unsupported,
                        "live Holder does not support terminal-clear-v1",
                    ));
                }
                let alt_screen = self
                    .shared
                    .remote_grid
                    .lock()
                    .expect("remote grid")
                    .as_ref()
                    .is_some_and(|remote| remote.mirror.modes().0);
                if alt_screen {
                    return Ok(false);
                }
                client.clear_terminal()?;
                Ok(true)
            }
            Transport::Direct(_) => Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "this session's terminal cannot be cleared from the Engine",
            )),
        }
    }

    /// How many local resets this Session has applied; tests and callers
    /// observing the boundary use it, clients see it through a full grid.
    pub fn reset_generation(&self) -> u64 {
        self.shared.reset_generation.load(Ordering::SeqCst)
    }

    /// An inline image this session's terminal placed, by anchor key.
    /// `None` for a remote session, an unknown key or an evicted image.
    pub fn inline_image(&self, key: &str) -> Option<diri_terminal_state::StoredImage> {
        self.shared.screen.lock().expect("screen").inline_image(key)
    }

    /// The remote client that serves this session's inline images, when its
    /// live Holder negotiated `inline-images-v1`. Reads through it wait on
    /// the network, so callers must not hold the Registry while they do.
    pub fn remote_inline_images(&self) -> Option<Arc<RemoteSessionClient>> {
        match &self.transport {
            Transport::Remote(client) if client.supports_inline_images() => {
                Some(Arc::clone(client))
            }
            _ => None,
        }
    }

    /// Launches a deferred spawn now at `cols`×`rows`, a size its caller
    /// already knows (the pane it opens in, or the size a client last gave
    /// any session), instead of waiting for its pane to report one. A pane
    /// that then reports a different size resizes the child like any other
    /// resize. False when the session was not waiting to launch.
    pub fn launch_at(&self, cols: u16, rows: u16) -> bool {
        self.deferred.as_ref().is_some_and(|deferred| {
            let (cols, rows) = diri_proto::clamp_terminal_size(i64::from(cols), i64::from(rows), 2);
            deferred.propose_size(cols, rows)
        })
    }

    pub fn resize(&self, cols: u16, rows: u16) -> std::io::Result<()> {
        if let Some(reflow) = self.resize_pty(cols, rows)? {
            self.write_reports(&reflow.apply());
        }
        Ok(())
    }

    /// Writes reports a program asked to receive (DECSET 2031 and 2048) when
    /// something outside its output changed. They are not typed input: no
    /// keyboard admission, no echo or prompt tracking. A failed write is
    /// dropped like any reply to a program that has gone.
    pub(crate) fn write_reports(&self, reports: &[u8]) {
        if !reports.is_empty() && !matches!(self.transport, Transport::Remote(_)) {
            let _ = self.write_raw(reports);
        }
    }

    /// Answers color queries from `palette` from now on, and tells a program
    /// that asked for color-scheme reports when light/dark changed. A remote
    /// session's Holder answers its own queries; a `query-replies-v1` one is
    /// sent the palette.
    pub fn apply_terminal_palette(&self, palette: Option<diri_proto::TerminalPalette>) {
        if let Transport::Remote(client) = &self.transport {
            if let Some(palette) = palette {
                let _ = client.send_palette(palette);
            }
            return;
        }
        let reports = {
            let mut screen = self.shared.screen.lock().expect("screen");
            screen.set_palette(palette);
            screen.take_unsolicited()
        };
        self.write_reports(&reports);
    }

    /// Resizes the PTY now and returns the emulator reflow still owed, for
    /// the caller to run after releasing the Registry lock. The PTY half is
    /// a syscall or one Holder stream write; the reflow re-wraps up to
    /// 10,000 history rows and took 8–43 ms per drag step, during which the
    /// Registry lock used to stall every other session's input.
    pub(crate) fn resize_pty(&self, cols: u16, rows: u16) -> std::io::Result<Option<MirrorResize>> {
        // Every entry clamps already; this is the one chokepoint that sizes
        // the PTY and the emulator, so it holds the bound for all of them.
        let (cols, rows) = diri_proto::clamp_terminal_size(i64::from(cols), i64::from(rows), 2);
        // Before the deferred exec, the FIRST client size decides the launch
        // geometry — record it and push the exec back so the viewport can
        // settle; the emulator is resized at launch, not per proposal.
        if let Some(deferred) = &self.deferred
            && deferred.propose_size(cols, rows)
        {
            return Ok(None);
        }
        let pixels = text_area_pixels(&self.shared, cols, rows);
        match &self.transport {
            Transport::Direct(pty) => pty
                .lock()
                .expect("pty")
                .resize_with_pixels(cols, rows, pixels)?,
            Transport::Held(client) => client
                .resize_with_pixels(cols, rows, pixels)
                .map_err(holder_io_error)?,
            Transport::Remote(client) => client.resize(cols, rows)?,
        }
        // Recorded in PTY order: callers resize the PTY under the Registry
        // lock, so the newest record is always the PTY's current size.
        *self.shared.requested_size.lock().expect("requested size") = Some((cols, rows));
        Ok(Some(MirrorResize {
            shared: Arc::clone(&self.shared),
        }))
    }

    /// Feeds an out-of-band signal — a hook callback, a notify — into the
    /// reducer.
    pub fn feed_signal(&self, signal: StatusSignal) -> ReducerOutcome {
        self.feed_identified_signal(signal, Default::default())
    }

    pub fn feed_identified_signal(
        &self,
        signal: StatusSignal,
        identity: crate::attention::SignalIdentity,
    ) -> ReducerOutcome {
        let outcome = self
            .shared
            .reducer
            .lock()
            .expect("reducer")
            .reduce_identified(signal, identity, SystemTime::now());
        apply(&self.shared, &outcome);
        // The signal may have started a turn whose timers need ticks.
        self.shared.pump_wake.ring();
        outcome
    }

    pub fn claude_hook(&self, hook: ClaudeHook, is_subagent: bool) -> ReducerOutcome {
        self.feed_signal(StatusSignal::ClaudeHook {
            hook,
            is_subagent,
            pending_work: None,
        })
    }

    /// Ends the session, killing the child's whole tree.
    pub fn terminate(&mut self, grace: Duration) -> std::io::Result<Exit> {
        self.shared
            .terminate_requested
            .store(true, Ordering::SeqCst);
        let result = self.stop_incarnation(grace);
        settle_terminate_request(&self.shared, &result);
        result
    }

    fn stop_incarnation(&mut self, grace: Duration) -> std::io::Result<Exit> {
        // Killed before the deferred exec: there is no child. Cancel wakes
        // the launcher (which double-checks under the same lock, killing a
        // child it raced into existence), and the session records a kill.
        if let Some(deferred) = &self.deferred
            && deferred.cancel()
        {
            self.shared.stop.store(true, Ordering::SeqCst);
            if let Some(pump) = self.pump.take() {
                let _ = pump.join();
                self.shared.held_pump.wait_ended();
            }
            let exit = Exit::Signal(diri_platform::signals::SIGKILL);
            conclude_exit(&self.shared, Some(exit), exit_facts(Some(exit)), false);
            return Ok(exit);
        }
        let exit = match &self.transport {
            Transport::Direct(pty) => terminate_direct(pty, grace)?,
            Transport::Held(client) => {
                // The holder escalates TERM → KILL itself; wait for the exit
                // marker to land in the log so the recorded exit is the real
                // one.
                if let Err(error) = client.kill_tree()
                    && !self.shared.exited.load(Ordering::SeqCst)
                {
                    return Err(holder_io_error(error));
                }
                let deadline = std::time::Instant::now() + grace + Duration::from_secs(1);
                while std::time::Instant::now() < deadline {
                    if self.shared.exited.load(Ordering::SeqCst) {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(20));
                }
                let confirmed = *self.shared.exit.lock().expect("exit");
                confirmed
                    .or_else(|| accept_markerless_exit(&self.shared, client))
                    .or_else(|| stop_stranded_child(&self.shared, client, grace))
                    .ok_or_else(|| {
                        std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "Holder did not confirm Agent exit; the session remains tracked",
                        )
                    })?
            }
            // `kill` also stops the per-session Holder. Do this even when
            // the Agent already exited naturally; an explicit lifecycle
            // termination must not leave an idle remote owner behind.
            Transport::Remote(client) => stop_remote(&self.shared, client, grace)?,
        };
        self.shared.stop.store(true, Ordering::SeqCst);
        self.shared.pump_wake.ring();
        if let Transport::Remote(client) = &self.transport {
            client.close();
        }
        if let Some(pump) = self.pump.take() {
            let _ = pump.join();
            self.shared.held_pump.wait_ended();
        }
        Ok(exit)
    }
}

impl Drop for Session {
    /// Dropping a session ends the *watch*; what happens to the child depends
    /// on who owns the PTY.
    ///
    /// Direct: the child has to go, not merely be forgotten — the pump thread
    /// cannot be reclaimed while the terminal has a writer, and a forgotten
    /// child would keep running with nothing watching or reaping it.
    ///
    /// Held: the child is deliberately left running. Surviving the owner is
    /// the holder's whole purpose; a restarted daemon adopts it via
    /// [`Session::adopt`].
    fn drop(&mut self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        // A parked held pump sees `stop` only once woken.
        self.shared.pump_wake.ring();
        // An attach pump idles on this wake source; a replacement Session has
        // a new one, so tell the pump to go and look for it.
        self.shared.grid_wake.notify();
        // A drop while the exec is still deferred wakes the launcher so the
        // join below is prompt; the child was never spawned.
        if let Some(deferred) = &self.deferred {
            let _ = deferred.cancel();
        }
        if let Transport::Direct(pty) = &self.transport
            && !self.shared.exited.load(Ordering::SeqCst)
            && let Ok(pty) = pty.lock()
        {
            let _ = pty.kill_group(diri_platform::signals::SIGKILL);
        }
        if let Transport::Remote(client) = &self.transport {
            client.close();
        }
        if let Some(pump) = self.pump.take() {
            let _ = pump.join();
            self.shared.held_pump.wait_ended();
        }
    }
}

/// The PTY's text area in pixels (`ws_xpixel`/`ws_ypixel`): what image tools
/// such as `kitten icat` size their output from. Zero where unknown.
fn text_area_pixels(shared: &Shared, cols: u16, rows: u16) -> (u16, u16) {
    shared
        .cell_pixels
        .map_or((0, 0), |cell| scale_cells(cell, cols, rows))
}

/// [`text_area_pixels`] for a local PTY spawned before its session state.
fn launch_pixels(cols: u16, rows: u16) -> (u16, u16) {
    scale_cells(diri_terminal_state::DEFAULT_CELL_PIXELS, cols, rows)
}

fn scale_cells((width, height): (u16, u16), cols: u16, rows: u16) -> (u16, u16) {
    (cols.saturating_mul(width), rows.saturating_mul(height))
}

fn new_shared(
    spec: &SessionSpec,
    log: OutputLog,
    engine: &ManifestEngine,
    fresh: bool,
) -> Arc<Shared> {
    let manifest_version = engine
        .manifest(&spec.manifest_id)
        .map(|manifest| manifest.version.clone());
    let reducer = StatusReducer::new(spec.authority, SystemTime::now())
        .with_manifest(spec.manifest_id.clone(), manifest_version)
        .with_program_reporters(engine.program_reporters())
        .with_attention_storage(
            &spec.logs_dir.join(format!("{}.attention.sqlite", spec.id)),
            fresh,
        );
    let initial_status = reducer.status().clone();
    let initial_detail = reducer
        .attention_state()
        .and_then(|state| state.active_requests().find(|event| event.blocking))
        .and_then(|event| event.detail.clone());
    let initial_completion = reducer
        .attention_state()
        .and_then(|state| {
            state
                .events
                .iter()
                .rev()
                .find(|event| event.kind == diri_proto::attention::AttentionKind::Completion)
        })
        .map(|event| event.occurred_at);
    let launched_at = fresh.then(Instant::now);
    Arc::new(Shared {
        holder_identity: std::sync::OnceLock::new(),
        reset_requested: AtomicBool::new(false),
        clear_requested: AtomicBool::new(false),
        reset_generation: AtomicU64::new(0),
        completed: Mutex::new(None),
        keyboard_known: AtomicBool::new(true),
        secret_input: AtomicBool::new(false),
        id: spec.id.clone(),
        find_owner: {
            static NEXT: AtomicU64 = AtomicU64::new(1);
            let stamp = SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos();
            let serial = NEXT.fetch_add(1, Ordering::Relaxed);
            format!("{}-{stamp}-{serial}", std::process::id())
        },
        find_capture_revision: AtomicU64::new(0),
        status: Mutex::new(initial_status),
        needs_input: Mutex::new(initial_detail),
        last_turn_completed_at: Mutex::new(initial_completion),
        title: Mutex::new(None),
        prompt_title: Mutex::new(None),
        prompt_input: Mutex::new(PromptInputState::default()),
        log: Mutex::new(log),
        screen: Mutex::new({
            // The pump feeds every Holder frame (about a kilobyte while output
            // streams) and releases streaming memory once it settles.
            let (cols, rows) = (spec.pty.cols as usize, spec.pty.rows as usize);
            // Only a local session's own emulator feeds the client grid; a
            // remote session's grid, image anchors and pixels come from its
            // Holder (`inline-images-v1`), so storing images here too would
            // cost memory for pixels nobody reads. A remote mirror's replies
            // never reach the program, so it answers nothing new either.
            if spec.remote.is_none() {
                // The local Engine is the input owner and the App encodes the
                // negotiated flags, so programs may enable kitty keyboard
                // reporting here.
                let mut screen = HeadlessScreen::new_with_keyboard_enhancements(cols, rows)
                    .with_notifications()
                    .with_inline_images()
                    .with_host_replies(TERMINAL_VERSION)
                    .keeping_spare_rows_until_idle();
                screen.set_palette(terminal_palette());
                screen
            } else {
                HeadlessScreen::new(cols, rows)
                    .with_notifications()
                    .keeping_spare_rows_until_idle()
            }
        }),
        cell_pixels: spec
            .remote
            .is_none()
            .then_some(diri_terminal_state::DEFAULT_CELL_PIXELS),
        requested_size: Mutex::new(None),
        reducer: Mutex::new(reducer),
        exit: Mutex::new(None),
        exited: AtomicBool::new(false),
        stop: AtomicBool::new(false),
        state_version: AtomicU64::new(0),
        state_watcher: Default::default(),
        last_hot: AtomicU64::new(unix_secs()),
        last_interaction: AtomicU64::new(0),
        artifacts: Mutex::new(Vec::new()),
        input_gate: Mutex::new(InputGate::Open),
        lost_launch_input: std::sync::atomic::AtomicU64::new(0),
        child_pid: std::sync::atomic::AtomicI32::new(0),
        remote_grid: Mutex::new(None),
        remote_output_offset: AtomicU64::new(0),
        held_screen_offset: AtomicU64::new(0),
        held_parsed_bytes: AtomicU64::new(0),
        awaiting_redraw: AtomicBool::new(false),
        full_publication_due: AtomicBool::new(false),
        grid_wake: GridWake::for_agent(&spec.manifest_id),
        agent: spec.manifest_id.clone(),
        launched_at,
        exec_at: Mutex::new(launched_at),
        ran: Mutex::new(None),
        terminate_requested: AtomicBool::new(false),
        remote_stopping: AtomicBool::new(false),
        exit_recorded: AtomicBool::new(false),
        agent_exit: Mutex::new(None),
        bell: AtomicBool::new(false),
        relaunch_notice: engine
            .manifest(&spec.manifest_id)
            .and_then(|manifest| manifest.agent.as_ref())
            .filter(|agent| agent.return_to_login_shell)
            .and_then(|agent| agent.relaunch_notice.clone())
            .filter(|notice| !notice.is_empty()),
        relaunch_requested: AtomicBool::new(false),
        agent_ended: AtomicBool::new(false),
        agent_exits: AtomicU64::new(0),
        life: NEXT_LIFE.fetch_add(1, Ordering::Relaxed),
        echo_request: Mutex::new(None),
        pump_wake: PumpWake::default(),
        history_swap: Mutex::new(None),
        page_out_requested: AtomicBool::new(false),
        held_pump: HeldPumpLatch::default(),
        foreground_job: std::sync::atomic::AtomicU8::new(0),
        foreground: Mutex::new(ForegroundProgram::default()),
        progress: Mutex::new(ProgressTrack::default()),
        program_status: Mutex::new(ProgramStatusTrack::default()),
        builtin_prompt: AtomicBool::new(false),
        known_agents: if spec.manifest_id == "shell" {
            known_agents(engine)
        } else {
            Vec::new()
        },
    })
}

fn known_agents(engine: &ManifestEngine) -> Vec<KnownAgent> {
    engine
        .ids()
        .into_iter()
        .filter_map(|id| engine.manifest(id))
        .filter(|manifest| !matches!(manifest.id.as_str(), "shell" | "generic"))
        .filter_map(|manifest| {
            let binary = manifest.agent.as_ref()?.binary.clone()?;
            #[cfg(not(unix))]
            let _ = binary;
            Some(KnownAgent {
                #[cfg(unix)]
                binary,
                manifest_id: manifest.id.clone(),
                manifest_version: manifest.version.clone(),
                #[cfg(unix)]
                reads_screen: !manifest.rules.is_empty(),
            })
        })
        .collect()
}

/// The Holder's spawn-time child record for this incarnation, as a stat that
/// can bind the run but never claims the child is alive. A record from an
/// earlier incarnation (a relaunch under the same session id) starts at a
/// different log offset and is ignored.
fn child_record_stat(paths: &HolderPaths, floor: u64) -> Option<HolderStat> {
    let record = crate::holder::protocol::HolderChildRecord::read(&paths.child_record()).ok()?;
    (record.epoch_offset == floor && record.child_identity.is_some()).then(|| record.as_stat())
}

/// Waits for a freshly launched holder and returns the exit-marker floor.
/// A directory event wakes the next probe when the control socket appears.
/// Keep the bounded timer for older holders and platforms without kqueue.
///
/// Any stat answer attaches — `alive: false` just means the child already
/// exited, and the pump will find its marker. A child so short-lived that the
/// holder has *already cleaned up* is attached by evidence instead: the log
/// advancing past the pre-spawn tail proves the holder ran and wrote a
/// marker.
fn wait_for_holder(
    client: &HolderClient,
    logs_dir: &Path,
    session_id: &str,
    pre_spawn_tail: u64,
) -> Result<(u64, Option<HolderStat>), crate::holder::HolderError> {
    let deadline = Instant::now() + HOLDER_READY_TIMEOUT;
    let mut directory = client
        .socket_path
        .parent()
        .and_then(log_watch::LogWatcher::new);
    for delay in crate::holder::readiness_delays() {
        if Instant::now() >= deadline {
            break;
        }
        if let Ok(stat) = client.stat() {
            return Ok((stat.epoch_offset.unwrap_or(pre_spawn_tail), Some(stat)));
        }
        if let Ok(mut log) = OutputLog::reader(logs_dir, session_id) {
            log.refresh_from_disk();
            if log.tail_offset() > pre_spawn_tail {
                return Ok((pre_spawn_tail, None));
            }
        }
        if let Some(watch) = directory.as_mut() {
            watch.wait(delay);
        } else {
            std::thread::sleep(delay);
        }
    }
    Err(crate::holder::HolderError::Launch(
        "holder did not become ready".into(),
    ))
}

/// A Holder that answers after its launch was given up on runs an Agent no
/// tab shows: stop it, unless the session was dropped or replaced first.
fn stop_late_holder(shared: &Shared, client: &HolderClient) {
    let deadline = Instant::now() + LATE_HOLDER_WATCH;
    while Instant::now() < deadline && !shared.stop.load(Ordering::SeqCst) {
        if client.is_alive() {
            let stopped = client.kill_tree().is_ok();
            diri_telemetry::incident!(
                "session.late_holder_stopped",
                session = diri_telemetry::id(&shared.id),
                stopped = stopped,
            );
            return;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn holder_io_error(error: crate::holder::HolderError) -> std::io::Error {
    match error {
        crate::holder::HolderError::PartialWrite {
            written,
            total,
            reason,
        } => PartialInputDelivery {
            delivered: written,
            total,
            reason,
        }
        .into_io(),
        error => std::io::Error::other(error.to_string()),
    }
}

/// Input refused because the deferred launch it was waiting for failed.
fn launch_failed_input(bytes: &[u8]) -> std::io::Error {
    PartialInputDelivery {
        delivered: 0,
        total: bytes.len() as u64,
        reason: "the session failed to launch".into(),
    }
    .into_io()
}

/// Replaces control characters other than `\n`, `\r` and `\t` with a space,
/// so text framed in `ESC[200~ ... ESC[201~` cannot close the envelope early
/// (#275). Replacing one-for-one never deletes, so no marker can reassemble.
/// Mirrors `diri_term::keys::paste`; kept local since this crate does not
/// depend on `diri-term`.
fn sanitize_paste_text(text: &str) -> String {
    text.chars()
        .map(|ch| {
            if ch.is_control() && !matches!(ch, '\n' | '\r' | '\t') {
                ' '
            } else {
                ch
            }
        })
        .collect()
}

#[cfg(test)]
mod paste_text_sanitize_tests {
    use super::sanitize_paste_text;

    /// Issue #275, audited for `Session::paste_text`: an injected prompt
    /// that opens with the paste end-marker must not be able to close the
    /// envelope early and let the rest submit ahead of the real, separate
    /// Enter that `send_text` sends afterwards.
    #[test]
    fn embedded_end_marker_cannot_survive_sanitizing() {
        let framed = format!(
            "\x1b[200~{}\x1b[201~",
            sanitize_paste_text("\x1b[201~printf x\r")
        );
        let bytes = framed.as_bytes();
        let end_marker_positions: Vec<usize> = bytes
            .windows(6)
            .enumerate()
            .filter(|(_, window)| *window == b"\x1b[201~")
            .map(|(index, _)| index)
            .collect();
        assert_eq!(end_marker_positions, vec![bytes.len() - 6]);
        assert!(!bytes[6..bytes.len() - 6].contains(&0x1b));
    }

    /// Split-marker bytes must not reassemble once the embedded ESC is gone.
    #[test]
    fn nested_partial_markers_cannot_reassemble_after_sanitizing() {
        let sanitized = sanitize_paste_text("\x1b[20\x1b[201~1~");
        assert!(!sanitized.contains('\x1b'));
    }

    #[test]
    fn ordinary_text_and_newlines_are_untouched() {
        assert_eq!(
            sanitize_paste_text("one\ntwo\r\nthree\tfour"),
            "one\ntwo\r\nthree\tfour"
        );
        assert_eq!(sanitize_paste_text("café 🎉"), "café 🎉");
    }
}

/// Applies a reducer outcome to the shared state, bumping the state version
/// only when something observable actually changed — that version is what the
/// registry watcher polls instead of deep-diffing records.
fn apply(shared: &Shared, outcome: &ReducerOutcome) {
    let mut changed = outcome.attention_changed;
    if let Some(status) = &outcome.status_change {
        // Before the status: a view that reads the exit also reads how long
        // the child ran, so a command's tab policy never sees one alone.
        if matches!(status, SessionStatus::Exited(_)) {
            let mut ran = shared.ran.lock().expect("ran");
            if ran.is_none() {
                *ran = shared
                    .exec_at
                    .lock()
                    .expect("exec at")
                    .map(|exec| exec.elapsed());
            }
        }
        {
            let mut current = shared.status.lock().expect("status");
            if *current != *status {
                diri_telemetry::debug_event!(
                    "session.status",
                    session = diri_telemetry::id(&shared.id),
                    from = crate::telemetry::status_name(&current),
                    to = crate::telemetry::status_name(status),
                );
                *current = status.clone();
                changed = true;
            }
        }
        if matches!(status, SessionStatus::Exited(_)) {
            shared.exited.store(true, Ordering::SeqCst);
        }
    }
    if let Some(detail) = &outcome.needs_input {
        let mut current = shared.needs_input.lock().expect("needs input");
        if current.as_ref() != Some(detail) {
            *current = Some(detail.clone());
            changed = true;
        }
    }
    if outcome.turn_completed {
        *shared
            .last_turn_completed_at
            .lock()
            .expect("last turn completed") = Some(diri_proto::DateMillis::from(SystemTime::now()));
        changed = true;
    }
    // The reducer already suppresses evidence with unchanged structured
    // meaning, so an emitted value always warrants a record/UI refresh.
    changed |= outcome.status_evidence.is_some();
    // Leaving a needs-input state clears the pending detail, so the UI does not
    // keep showing a prompt that has been answered, or one whose process died.
    if matches!(
        outcome.status_change,
        Some(SessionStatus::Working | SessionStatus::Idle | SessionStatus::Exited(_))
    ) {
        let mut current = shared.needs_input.lock().expect("needs input");
        if current.is_some() {
            *current = None;
            changed = true;
        }
    }
    if changed {
        shared.bump_state_version();
    }
}

/// Where a foreground sample's process ids live. Only a local shell's can be
/// inspected; a remote one names processes on another host.
#[derive(Clone, Copy, PartialEq, Eq)]
enum SampleHost {
    Local,
    Remote,
}

fn apply_foreground_sample(
    shared: &Shared,
    manifest_id: &str,
    child_pid: i32,
    foreground_pgid: Option<i32>,
    host: SampleHost,
) {
    if manifest_id != "shell" {
        return;
    }
    let Some(running) = crate::status::foreground_job_running(child_pid, foreground_pgid) else {
        return;
    };
    // No job, yet the shell is asking for a line on behalf of the command it
    // runs: fish's `read` builtin. To the status it is a job waiting on its
    // line, which the line probe then reports. Only the shell's own marks
    // say so, and only a local shell's foreground is known to be the shell.
    let builtin_prompt = !running && host == SampleHost::Local && shell_prompts_in_command(shared);
    shared
        .builtin_prompt
        .store(builtin_prompt, Ordering::SeqCst);
    shared
        .foreground_job
        .store(if running { 2 } else { 1 }, Ordering::SeqCst);
    progress_follows_job(shared, foreground_pgid.filter(|_| running));
    let agent: Option<Lend<'_>> = match host {
        #[cfg(unix)]
        SampleHost::Local => {
            observe_foreground_program(shared, child_pid, foreground_pgid, running)
        }
        // ConPTY exposes neither a foreground process group nor another
        // process's cwd/line-wait state. Preserve unknown observations.
        #[cfg(windows)]
        SampleHost::Local => None,
        SampleHost::Remote => None,
    };
    let now = SystemTime::now();
    let outcome = {
        let mut reducer = shared.reducer.lock().expect("reducer");
        let outcome = match agent {
            Some(Lend::Screen(agent)) => {
                reducer.lend_to_agent(&agent.manifest_id, Some(&agent.manifest_version), now)
            }
            Some(Lend::Activity(id)) => reducer.lend_to_activity(id, now),
            None if reducer.foreground_agent().is_some() => {
                reducer.return_from_agent(running || builtin_prompt, now)
            }
            None => reducer.reduce(
                StatusSignal::ForegroundJob {
                    running: running || builtin_prompt,
                },
                now,
            ),
        };
        let read_as = reducer.foreground_agent().map(str::to_owned);
        shared.foreground.lock().expect("foreground").read_as = read_as;
        outcome
    };
    apply(shared, &outcome);
}

/// Names a local shell's foreground job and reads its working directory,
/// returning how to read the Agent that job is, when it is one: by its
/// manifest's screen rules, or by its output when it is known only by name.
/// A manifest Agent without screen rules is left to the shell's job tracking.
///
/// A job's name is read once per process group. A group seen before its
/// leader has exec'd still carries the shell's own name; that read is not
/// kept, so samples in the next [`JOB_NAME_SETTLE`] try again. Nothing is
/// read until the job has lasted [`JOB_NAME_DELAY`].
#[cfg(unix)]
fn observe_foreground_program(
    shared: &Shared,
    child_pid: i32,
    foreground_pgid: Option<i32>,
    running: bool,
) -> Option<Lend<'_>> {
    let job = foreground_pgid.filter(|_| running);
    let mut changed = false;
    let mut foreground = shared.foreground.lock().expect("foreground");
    if foreground.group != job {
        foreground.group = job;
        foreground.group_seen_at = Some(Instant::now());
        foreground.ports_read_at = None;
        changed |= foreground.name.take().is_some();
        foreground.agent = None;
        changed |= !std::mem::take(&mut foreground.ports).is_empty();
    }
    // What the job serves, read on the same terms as its name: once it has
    // held the foreground long enough to name the tab, then again while it
    // runs, since a server listens a while after it starts.
    let held = foreground
        .group_seen_at
        .is_some_and(|seen_at| seen_at.elapsed() >= JOB_NAME_DELAY);
    let ports_due = foreground
        .ports_read_at
        .is_none_or(|read_at| read_at.elapsed() >= JOB_PORTS_REFRESH);
    if let Some(group) = job.filter(|_| held && ports_due) {
        foreground.ports_read_at = Some(Instant::now());
        let ports = diri_pty::foreground::listening_ports(group as u32).unwrap_or_default();
        if foreground.ports != ports {
            foreground.ports = ports;
            changed = true;
        }
    }
    let naming = foreground.name.is_none()
        && foreground.group_seen_at.is_some_and(|seen_at| {
            let held = seen_at.elapsed();
            held >= JOB_NAME_DELAY && held < JOB_NAME_DELAY + JOB_NAME_SETTLE
        });
    if let Some(group) = job.filter(|_| naming)
        && let Ok(name) = diri_pty::foreground::program_name(group as u32)
        && diri_pty::foreground::program_name(child_pid as u32).ok() != Some(name.clone())
    {
        foreground.agent = recognize_agent(&shared.known_agents, &name, group);
        foreground.name = Some(name);
        changed = true;
    }
    let cwd_due = foreground
        .cwd_read_at
        .is_none_or(|read_at| read_at.elapsed() >= SHELL_CWD_REFRESH);
    if !running && child_pid > 0 && cwd_due {
        foreground.cwd_read_at = Some(Instant::now());
        if let Ok(cwd) = diri_pty::foreground::working_directory(child_pid as u32)
            && foreground.cwd.as_deref() != Some(cwd.as_str())
        {
            foreground.cwd = Some(cwd);
            changed = true;
        }
    }
    let agent = foreground.agent.and_then(|agent| match agent {
        ForegroundAgent::Manifest(index) => {
            let agent = &shared.known_agents[index];
            agent.reads_screen.then_some(Lend::Screen(agent))
        }
        ForegroundAgent::Activity(id) => Some(Lend::Activity(id)),
    });
    drop(foreground);
    if changed {
        shared.bump_state_version();
    }
    agent
}

/// One Holder stat answers both questions the pump has about the PTY itself:
/// which job is in the foreground, and whether the child is reading a secret.
///
/// A shell is asked whenever it is due, as it already was for its foreground
/// job. Other sessions are asked only while a password prompt is possible at
/// all, so an agent's composer never pays for the round trip.
///
/// Returns what the holder said about its own liveness, when it was asked: a
/// stat is the same request the liveness probe makes, so a caller that just
/// sampled need not connect a second time to learn it.
fn sample_held_pty_facts(
    shared: &Shared,
    client: &HolderClient,
    manifest_id: &str,
) -> Option<bool> {
    let shell = manifest_id == "shell";
    if !shell && !secret_input_plausible(shared) {
        record_secret_input(shared, false);
        return None;
    }
    let probe = shell && line_probe_due(shared) == Some(true);
    let stat = if probe {
        client.stat_with_line_probe()
    } else {
        client.stat()
    }
    .ok()?;
    if shell {
        shared.child_pid.store(stat.child_pid, Ordering::SeqCst);
        apply_foreground_sample(
            shared,
            manifest_id,
            stat.child_pid,
            stat.foreground_pid,
            SampleHost::Local,
        );
    }
    // A Holder that predates the field omits it: not known to be secret.
    record_secret_input(shared, stat.secret_input == Some(true));
    if shell {
        match line_probe_due(shared) {
            // Asked, and a Holder that predates the probe did not answer.
            Some(true) if probe => match stat.awaiting_line {
                // Output the Holder wrote before it answered has not reached
                // the screen or the settle yet: the question, if it is one,
                // is read on a later sample.
                Some(true)
                    if shared.held_screen_offset.load(Ordering::SeqCst) < stat.log_offset => {}
                Some(awaiting) => apply_line_wait(shared, awaiting),
                None => {}
            },
            Some(false) => apply_line_wait(shared, false),
            _ => {}
        }
    }
    Some(stat.alive)
}

/// Whether a shell's reducer wants to know if its job waits on a line:
/// `Some(true)` to ask the PTY owner, `Some(false)` when the answer is
/// already "no" (a full-screen program owns the terminal), `None` when
/// nothing needs asking.
fn line_probe_due(shared: &Shared) -> Option<bool> {
    let wanted = shared
        .reducer
        .lock()
        .expect("reducer")
        .wants_line_probe(SystemTime::now());
    wanted.then(|| !shared.screen.lock().expect("screen").is_alt_screen())
}

/// Asks a directly owned PTY whether the shell's job waits on a line, when
/// the reducer wants to know.
#[cfg(unix)]
fn probe_direct_line_wait(shared: &Shared, pty: &Mutex<Pty>) {
    match line_probe_due(shared) {
        Some(true) => {
            let awaiting = pty.lock().is_ok_and(|pty| pty.job_awaits_line());
            apply_line_wait(shared, awaiting);
        }
        Some(false) => apply_line_wait(shared, false),
        None => {}
    }
}

#[cfg(windows)]
fn probe_direct_line_wait(_shared: &Shared, _pty: &Mutex<Pty>) {
    // Unknown on ConPTY; do not fabricate a negative observation.
}

/// Whether the shell drew a prompt inside the command line it runs, per its
/// `OSC 133` marks. See [`diri_terminal_state::ShellPhase::PromptInCommand`].
fn shell_prompts_in_command(shared: &Shared) -> bool {
    shared.screen.lock().expect("screen").shell_phase()
        == diri_terminal_state::ShellPhase::PromptInCommand
}

/// Folds a line-wait sample into the shell's status, with the question as
/// the screen shows it. Nothing is read from the screen while echo is off.
///
/// The shell's own prompt inside a command (fish's `read`) is a line wait
/// too; the PTY owner, which looks for a job, never reports it.
fn apply_line_wait(shared: &Shared, awaiting: bool) {
    let awaiting = awaiting || shared.builtin_prompt.load(Ordering::SeqCst);
    let prompt = awaiting.then(|| {
        let secret = shared.secret_input.load(Ordering::SeqCst);
        let line = (!secret).then(|| {
            let screen = shared.screen.lock().expect("screen");
            let (_, row, _) = screen.cursor();
            screen.row_text(usize::from(row))
        });
        crate::status::TerminalPrompt { line, secret }
    });
    let outcome = shared
        .reducer
        .lock()
        .expect("reducer")
        .reduce(StatusSignal::TerminalLine(prompt), SystemTime::now());
    apply(shared, &outcome);
}

/// A line-mode password prompt cannot coexist with the alternate screen or
/// with bracketed paste: the first is a full-screen program, the second a
/// composer that reads raw. Both are already known to the emulator, so
/// neither is worth asking the Holder about.
fn secret_input_plausible(shared: &Shared) -> bool {
    let screen = shared.screen.lock().expect("screen");
    !screen.is_alt_screen() && !screen.bracketed_paste()
}

/// Stores the PTY owner's termios sample, and wakes the attach pump when it
/// changed so the mode reaches the client although no cell did.
///
/// Editors and agent TUIs silence echo too, but in raw mode, which the owner
/// already excludes. The alternate screen is vetoed here as well, where the
/// emulator lives: whatever a full-screen program does to its line
/// discipline, it is not a password prompt.
fn record_secret_input(shared: &Shared, reading_secret: bool) -> bool {
    let secret = reading_secret && !shared.screen.lock().expect("screen").is_alt_screen();
    if shared.secret_input.swap(secret, Ordering::SeqCst) != secret {
        shared.grid_wake.notify();
    }
    secret
}

/// Whether a quiet tick should ask the holder for the shell's foreground
/// group. Each ask is a connection the holder has to wake for, and ten a
/// second for as long as a job runs bought nothing: a job starting or ending
/// moves bytes (the echoed newline, the next prompt), and those are sampled as
/// they arrive. What is left is the settle after output or input, and a slow
/// backstop for a change that moved no bytes at all (a job started with echo
/// off), which is late by at most [`LIVENESS_INTERVAL`].
///
/// Secret input rides the same samples and has the same shape: a password
/// prompt is printed as echo goes off, and the newline that answers it is
/// echoed just before echo comes back, which the settle then catches.
/// While output streams, how often the pump asks the Holder for PTY facts.
///
/// Each sample is a synchronous round trip to the Holder manager, which every
/// local session shares. Asked after every output frame, it cost a draining
/// shell a quarter of its pump time and serialized sessions behind one
/// another, so several busy terminals drained no faster than one. Nothing is
/// lost by pacing it: the settle after output stops (see
/// [`held_foreground_sample_due`]) still samples the final state, which is
/// when a password prompt or a new foreground program becomes visible.
const HELD_BUSY_SAMPLE_INTERVAL: Duration = Duration::from_millis(100);

fn held_busy_sample_due(since_sample: Option<Duration>) -> bool {
    since_sample.is_none_or(|since| since >= HELD_BUSY_SAMPLE_INTERVAL)
}

fn held_foreground_sample_due(
    since_activity: Option<Duration>,
    since_sample: Option<Duration>,
) -> bool {
    since_activity.is_some_and(|since| since <= FOREGROUND_SETTLE)
        || since_sample.is_none_or(|since| since >= LIVENESS_INTERVAL)
}

/// Whether an idle pump still has something on the clock that only a tick
/// would run: reducer timers, a slow foreground backstop while a job (which
/// can change without output) holds the terminal, progress waiting to go
/// stale, an artifact scan deferred by its rate limit, or an open
/// synchronized update waiting to be released.
fn idle_work_pending(
    shared: &Shared,
    manifest_id: &str,
    last_scan_at: Option<Instant>,
    last_scan_seq: u64,
) -> bool {
    // The streaming subscription and the input doorbell wake a parked
    // reader. Its caller already allows the PTY facts settle after activity;
    // recent interaction alone needs no further 100 ms timer.
    if shared.reducer.lock().expect("reducer").wants_tick() {
        return true;
    }
    let sampling = if manifest_id == "shell" {
        shared.foreground_job.load(Ordering::SeqCst) != 1
    } else {
        secret_input_plausible(shared)
    };
    if sampling {
        return true;
    }
    {
        let track = shared.progress.lock().expect("progress");
        if track.published.is_some() && track.job.is_none() {
            return true;
        }
    }
    let screen = shared.screen.lock().expect("screen");
    screen.in_synchronized_update()
        || (last_scan_at.is_some() && screen.content_seq() != last_scan_seq)
}

/// The page-out rung of a held pump's idle ladder, run each time the pump
/// parks while its history is still in memory. Once history has had no
/// output and no read for [`crate::history_swap::page_out_idle`], its sealed
/// blocks move to the session's encrypted swap file (see
/// [`crate::history_swap`]); until then, returns how long the pump may park
/// before that comes due, so the page-out takes the park's own timer and no
/// other wakeup. After a page-out, or with too little history to bother,
/// returns [`IDLE_PARK`] and is not called again until more output.
fn page_out_idle_history(
    shared: &Shared,
    checkpoint_path: &Path,
    quiet: &mut Option<(Instant, u64)>,
    paged: &mut bool,
    expedite: bool,
) -> Duration {
    let Some(idle) = crate::history_swap::page_out_idle() else {
        *paged = true;
        return IDLE_PARK;
    };
    let mut screen = shared.screen.lock().expect("screen");
    if screen.history_storage_bytes() < diri_terminal_state::PAGE_OUT_MIN_BYTES {
        *paged = true;
        return IDLE_PARK;
    }
    let reads = screen.history_reads();
    let now = Instant::now();
    let (since, seen) = quiet.get_or_insert((now, reads));
    if *seen != reads {
        // Someone is reading history: start the clock again.
        *since = now;
        *seen = reads;
    }
    let quiet_for = now.saturating_duration_since(*since);
    if !expedite && quiet_for < idle {
        return idle - quiet_for;
    }
    *paged = true;
    *quiet = None;
    let mut swap = shared.history_swap.lock().expect("history swap");
    let store: Arc<dyn diri_terminal_state::ColdStore> = match &*swap {
        Some(file) => Arc::clone(file) as _,
        None => {
            let logs_dir = checkpoint_path.parent().unwrap_or(Path::new("."));
            match crate::history_swap::SwapFile::new(logs_dir) {
                Ok(file) => {
                    *swap = Some(Arc::clone(&file));
                    file
                }
                Err(error) => {
                    diri_telemetry::warn_event!(
                        "session.history_page_out_failed",
                        session = diri_telemetry::id(&shared.id),
                        io = diri_telemetry::io_error(&error),
                    );
                    return IDLE_PARK;
                }
            }
        }
    };
    drop(swap);
    let started = Instant::now();
    match screen.page_out_history(&store) {
        Ok(report) => {
            HISTORY_PAGED_OUT_BYTES.fetch_add(report.bytes as u64, Ordering::Relaxed);
            diri_telemetry::debug_event!(
                "session.history_paged_out",
                session = diri_telemetry::id(&shared.id),
                payloads = report.payloads,
                bytes = report.bytes,
                already_stored = report.already_stored,
                kept_bytes = report.kept_bytes,
                micros = started.elapsed().as_micros() as u64,
            );
        }
        Err(error) => diri_telemetry::warn_event!(
            "session.history_page_out_failed",
            session = diri_telemetry::id(&shared.id),
            io = diri_telemetry::io_error(&error),
        ),
    }
    IDLE_PARK
}

/// Payload bytes every held session in this process has written to its
/// history swap, framing excluded.
pub static HISTORY_PAGED_OUT_BYTES: AtomicU64 = AtomicU64::new(0);

/// The descriptor an idle held pump may park on (unix only).
#[cfg(unix)]
fn park_descriptor(stream: &crate::holder::HolderOutputStream) -> Option<i32> {
    stream.wait_descriptor()
}

#[cfg(not(unix))]
fn park_descriptor(_stream: &crate::holder::HolderOutputStream) -> Option<i32> {
    None
}

/// Rows of scrollback each artifact scan covers besides the screen. Output
/// that scrolls off between two scans is still read, so a PR link printed
/// just before a long diff is not lost; the bound keeps a scan cheap.
const ARTIFACT_SCAN_HISTORY_ROWS: usize = 400;

/// Rescans the screen and recent scrollback for artifact URLs every ~2s,
/// only when the content actually changed and only when it plausibly
/// contains a URL — most screens never pay more than a substring check.
fn scan_artifacts_if_due(
    shared: &Shared,
    last_scan_at: &mut Option<std::time::Instant>,
    last_scan_seq: &mut u64,
) {
    if last_scan_at.is_some_and(|at| at.elapsed() < Duration::from_secs(2)) {
        return;
    }
    *last_scan_at = Some(std::time::Instant::now());
    let (seq, source) = {
        let mut screen = shared.screen.lock().expect("screen");
        let seq = screen.content_seq();
        if seq == *last_scan_seq {
            return;
        }
        (seq, screen.link_source(ARTIFACT_SCAN_HISTORY_ROWS))
    };
    *last_scan_seq = seq;
    if !crate::artifacts::may_contain_links(&source) {
        return;
    }
    let now = diri_proto::DateMillis::from(SystemTime::now());
    let mut artifacts = shared.artifacts.lock().expect("artifacts");
    *artifacts = crate::artifacts::scan(&source, &artifacts, now);
}

/// Follows one remote Holder through any number of short-lived SSH Bridges.
/// The Holder remains the PTY owner; a broken Bridge only advances this
/// reconnect loop. Offsets and grid sequences make every retry idempotent.
fn pump_remote(
    shared: Arc<Shared>,
    engine: Arc<ManifestEngine>,
    client: Arc<RemoteSessionClient>,
    manifest_id: String,
) {
    let mut reconnect_delay = REMOTE_RECONNECT_MIN;
    let mut reconnects = 0_u32;
    // Attempts since a Bridge last reached a live Holder. Spawning `ssh` is
    // not progress: a Bridge that cannot reach its socket exits before any
    // Hello, and resetting the delay on every spawn made that a tight loop of
    // several `ssh` processes a second per Session.
    let mut unreachable = 0_u32;
    while !shared.stop.load(Ordering::SeqCst) && !shared.exited.load(Ordering::SeqCst) {
        let output_offset = shared.remote_output_offset.load(Ordering::SeqCst);
        let grid_sequence = shared
            .remote_grid
            .lock()
            .expect("remote grid")
            .as_ref()
            .and_then(|state| state.mirror.sequence());
        let grid_resume = remote_grid_resume(&shared, &client);
        let mut resume = RemoteResume {
            offered: grid_resume.as_ref().map(|request| request.base_sequence),
            accepted: None,
        };
        let Ok((generation, mut output)) =
            client.connect(output_offset, grid_sequence, grid_resume)
        else {
            set_remote_reconnecting(&shared);
            reconnects = reconnects.saturating_add(1);
            unreachable = unreachable.saturating_add(1);
            if reconnects.is_multiple_of(3) && remote_inspection_exited(&shared, &client) {
                break;
            }
            wait_for_remote_retry(&shared, reconnect_delay);
            reconnect_delay = next_remote_reconnect_delay(reconnect_delay, unreachable);
            continue;
        };
        let disposition = pump_remote_connection(
            &shared,
            &engine,
            &client,
            generation,
            &mut output,
            &manifest_id,
            &mut resume,
        );
        client.disconnect(generation);
        if client.uncertain_effect()
            && !shared.stop.load(Ordering::SeqCst)
            && !shared.exited.load(Ordering::SeqCst)
        {
            diri_telemetry::error_event!(
                "remote.uncertain_input",
                session = diri_telemetry::id(&shared.id),
            );
            client.fail_closed();
            mark_remote_transport_failed(&shared);
            break;
        }
        match settle_during_stop(&shared, disposition) {
            RemoteConnectionDisposition::Continue => continue,
            RemoteConnectionDisposition::Reconnect => {
                if remote_connected(&shared) {
                    reconnect_delay = REMOTE_RECONNECT_MIN;
                    unreachable = 0;
                } else {
                    unreachable = unreachable.saturating_add(1);
                }
                set_remote_reconnecting(&shared);
                reconnects = reconnects.saturating_add(1);
                if reconnects.is_multiple_of(3) && remote_inspection_exited(&shared, &client) {
                    break;
                }
                wait_for_remote_retry(&shared, reconnect_delay);
                reconnect_delay = next_remote_reconnect_delay(reconnect_delay, unreachable);
            }
            RemoteConnectionDisposition::Exited | RemoteConnectionDisposition::Stopped => break,
            RemoteConnectionDisposition::Fatal => {
                diri_telemetry::error_event!(
                    "remote.connection_fatal",
                    session = diri_telemetry::id(&shared.id),
                    reconnects = reconnects,
                );
                client.fail_closed();
                mark_remote_transport_failed(&shared);
                break;
            }
        }
    }
    let _ = shared.log.lock().expect("log").flush();
}

/// A requested stop's `kill` revokes this Bridge's lease and refuses its
/// reconnect. That is the stop working: wait for it to record the exit
/// instead of failing the transport (and reporting an incident).
fn settle_during_stop(
    shared: &Shared,
    disposition: RemoteConnectionDisposition,
) -> RemoteConnectionDisposition {
    if disposition == RemoteConnectionDisposition::Fatal
        && shared.remote_stopping.load(Ordering::SeqCst)
    {
        RemoteConnectionDisposition::Reconnect
    } else {
        disposition
    }
}

/// What this Engine's mirror already shows, for a `grid-resume-v1` attach:
/// the Holder then sends only rows that differ instead of a Full Snapshot.
/// `None` (no seed yet, an older Holder, a grid too tall to describe) keeps
/// today's snapshot reseed.
fn remote_grid_resume(
    shared: &Shared,
    client: &RemoteSessionClient,
) -> Option<diri_proto::remote_pty::GridResume> {
    let epoch = client.last_controller_epoch();
    if !client.supports_grid_resume() || epoch == 0 {
        return None;
    }
    let key = RemoteSessionClient::grid_resume_key().ok()?;
    let remote = shared.remote_grid.lock().expect("remote grid");
    let remote = remote.as_ref()?;
    let base = remote.mirror.sequence()?;
    let (cols, rows) = remote.mirror.size();
    if rows > diri_proto::remote_pty::MAX_GRID_RESUME_ROWS {
        return None;
    }
    let digests = remote.mirror.row_digests(&key)?;
    let reset_generation = remote
        .reset_committed
        .as_ref()
        .map_or(0, |reset| reset.generation);
    Some(diri_proto::remote_pty::GridResume::new(
        epoch,
        base,
        reset_generation,
        cols,
        rows,
        &key,
        &digests,
    ))
}

/// One attach's `grid-resume-v1` exchange: the base sequence offered in
/// Hello, then the base the Holder accepted until its delta arrives.
#[derive(Debug, Default)]
struct RemoteResume {
    offered: Option<u64>,
    accepted: Option<u64>,
}

fn remote_inspection_exited(shared: &Shared, client: &RemoteSessionClient) -> bool {
    let Ok(inspection) = client.inspect() else {
        return false;
    };
    let RemoteProcessState::Exited { code, signal } = inspection.process_state else {
        return false;
    };
    record_remote_exit(shared, ProcessExit { code, signal });
    true
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RemoteConnectionDisposition {
    Continue,
    Reconnect,
    Exited,
    Stopped,
    Fatal,
}

fn pump_remote_connection(
    shared: &Shared,
    engine: &ManifestEngine,
    client: &RemoteSessionClient,
    generation: u64,
    output: &mut diri_platform::pipe::ChildStdout,
    manifest_id: &str,
    resume: &mut RemoteResume,
) -> RemoteConnectionDisposition {
    let mut codec = RemoteCodec::new();
    let mut buffer = [0_u8; 64 << 10];
    let mut replaying = false;
    let mut hello_accepted = false;
    let mut last_tick = SystemTime::now();
    let mut last_eval_seq = 0_u64;
    let mut last_scan_at = None;
    let mut last_scan_seq = 0_u64;
    let fd = output.as_raw_io();
    let Ok(mut write_wakeup) = client.take_write_wakeup(generation) else {
        return RemoteConnectionDisposition::Reconnect;
    };

    loop {
        if shared.stop.load(Ordering::SeqCst) {
            return RemoteConnectionDisposition::Stopped;
        }
        if shared.exited.load(Ordering::SeqCst) {
            return RemoteConnectionDisposition::Exited;
        }
        scan_artifacts_if_due(shared, &mut last_scan_at, &mut last_scan_seq);

        // The timeout below only paces reducer timers: Helper output and
        // queued input each have a descriptor in the poll and wake it at once,
        // and a stop closes the Bridge, which does too. So an idle, untouched
        // session takes the same stretched tick a held one does, instead of
        // ten wakeups a second per Forge tab for as long as the Engine runs.
        let tick = shared.quiet_tick();
        if last_tick.elapsed().unwrap_or_default() >= tick {
            last_tick = SystemTime::now();
            let outcome = shared
                .reducer
                .lock()
                .expect("reducer")
                .reduce(StatusSignal::Tick, last_tick);
            apply(shared, &outcome);
            expire_stale_progress(shared);
        }

        let pending_fd = match client.pending_write_fd(generation) {
            Ok(fd) => fd,
            Err(_) => return RemoteConnectionDisposition::Reconnect,
        };
        let mut descriptors = [
            diri_platform::poll::PollFd {
                fd,
                events: diri_platform::poll::POLLIN,
                revents: 0,
            },
            diri_platform::poll::PollFd {
                fd: write_wakeup.as_raw_io(),
                events: diri_platform::poll::POLLIN,
                revents: 0,
            },
            diri_platform::poll::PollFd {
                fd: pending_fd.as_ref().map_or(-1, AsRawIo::as_raw_io),
                events: diri_platform::poll::POLLOUT,
                revents: 0,
            },
        ];
        // SAFETY: the owned output, wakeup and cloned pending descriptors stay
        // alive throughout poll; generation checks precede every write.
        let ready = unsafe {
            diri_platform::poll::poll(
                descriptors.as_mut_ptr(),
                descriptors.len() as _,
                tick.as_millis() as i32,
            )
        };
        if ready < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return RemoteConnectionDisposition::Reconnect;
        }

        if ready == 0 {
            let now = SystemTime::now();
            let outcome = shared
                .reducer
                .lock()
                .expect("reducer")
                .reduce(StatusSignal::Tick, now);
            apply(shared, &outcome);
            expire_stale_progress(shared);
            last_tick = now;
            continue;
        }

        if descriptors[1].revents != 0 {
            let mut wake_bytes = [0; 256];
            while write_wakeup
                .read(&mut wake_bytes)
                .is_ok_and(|count| count > 0)
            {}
        }
        if (descriptors[1].revents != 0 || descriptors[2].revents != 0)
            && client.flush_pending(generation).is_err()
        {
            return RemoteConnectionDisposition::Reconnect;
        }
        if descriptors[0].revents == 0 {
            continue;
        }

        match output.read(&mut buffer) {
            Ok(0) => return RemoteConnectionDisposition::Reconnect,
            Ok(count) => {
                let messages = match codec.feed(&buffer[..count]) {
                    Ok(messages) => messages,
                    Err(_) => return RemoteConnectionDisposition::Fatal,
                };
                for message in messages {
                    let disposition = handle_remote_message(
                        shared,
                        engine,
                        client,
                        generation,
                        manifest_id,
                        &mut last_eval_seq,
                        &mut replaying,
                        &mut hello_accepted,
                        resume,
                        message,
                    );
                    if disposition != RemoteConnectionDisposition::Continue {
                        return disposition;
                    }
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return RemoteConnectionDisposition::Reconnect,
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_remote_message(
    shared: &Shared,
    engine: &ManifestEngine,
    client: &RemoteSessionClient,
    generation: u64,
    manifest_id: &str,
    last_eval_seq: &mut u64,
    replaying: &mut bool,
    hello_accepted: &mut bool,
    resume: &mut RemoteResume,
    message: RemoteMessage,
) -> RemoteConnectionDisposition {
    if !*hello_accepted && !matches!(message, RemoteMessage::HelloAck(_)) {
        return RemoteConnectionDisposition::Fatal;
    }
    if shared
        .remote_grid
        .lock()
        .expect("remote grid")
        .as_ref()
        .is_some_and(|remote| remote.reset_staged.is_some())
        && !matches!(
            &message,
            RemoteMessage::InputModes(_) | RemoteMessage::FullSnapshot(_)
        )
    {
        return RemoteConnectionDisposition::Fatal;
    }
    match message {
        RemoteMessage::HelloAck(acknowledgement) => {
            if *hello_accepted
                || client.validate_hello(&acknowledgement).is_err()
                || client
                    .accept_hello(generation, acknowledgement.controller_epoch)
                    .is_err()
            {
                return RemoteConnectionDisposition::Fatal;
            }
            client.observe_hello_capabilities(&acknowledgement);
            let offered = resume.offered.take();
            match acknowledgement.grid_resume {
                Some(diri_proto::remote_pty::GridResumeOutcome::Accepted { base_sequence }) => {
                    // A resume answers only the base this attach offered.
                    if offered != Some(base_sequence) {
                        return RemoteConnectionDisposition::Fatal;
                    }
                    diri_telemetry::count("remote.grid_resume.accepted", 1);
                    resume.accepted = Some(base_sequence);
                }
                Some(diri_proto::remote_pty::GridResumeOutcome::Declined { .. }) => {
                    diri_telemetry::count("remote.grid_resume.declined", 1);
                }
                None => {}
            }
            if let RemoteProcessState::Exited { code, signal } = acknowledgement.process_state {
                record_remote_exit(shared, ProcessExit { code, signal });
                return RemoteConnectionDisposition::Exited;
            }
            if let RemoteProcessState::Running { pid } = acknowledgement.process_state {
                shared.child_pid.store(pid as i32, Ordering::SeqCst);
                apply_foreground_sample(
                    shared,
                    manifest_id,
                    pid as i32,
                    acknowledgement.foreground_pid,
                    SampleHost::Remote,
                );
            }
            if let Some(remote) = shared.remote_grid.lock().expect("remote grid").as_mut() {
                remote.reset_required = client.supports_terminal_reset();
                remote.reset_staged = None;
                remote.keyboard = RemoteKeyboardProjection {
                    enhanced: acknowledgement.protocol.minor
                        >= diri_proto::remote_pty::ENHANCED_KEYBOARD_PROTOCOL_MINOR
                        && acknowledgement
                            .capabilities
                            .contains(&diri_proto::remote_pty::RemoteCapability::EnhancedKeyboard),
                    required: acknowledgement.protocol.minor
                        >= diri_proto::remote_pty::INPUT_MODES_PROTOCOL_MINOR
                        && acknowledgement
                            .capabilities
                            .contains(&diri_proto::remote_pty::RemoteCapability::InputModes),
                    ..RemoteKeyboardProjection::default()
                };
            }
            *hello_accepted = true;
            RemoteConnectionDisposition::Continue
        }
        RemoteMessage::Terminal(frame) => match frame.frame_type {
            FrameType::ReplayBegin => {
                shared
                    .screen
                    .lock()
                    .expect("screen")
                    .reset_notification_sequence();
                *replaying = true;
                RemoteConnectionDisposition::Continue
            }
            FrameType::ReplayEnd => {
                *replaying = false;
                RemoteConnectionDisposition::Continue
            }
            FrameType::Output => {
                let Some((offset, bytes)) = frame.output_payload() else {
                    return RemoteConnectionDisposition::Fatal;
                };
                match apply_remote_output(
                    shared,
                    engine,
                    manifest_id,
                    last_eval_seq,
                    offset,
                    bytes,
                    *replaying,
                    Some(client),
                ) {
                    Some(next_offset) => {
                        client.observe_output_offset(next_offset);
                        RemoteConnectionDisposition::Continue
                    }
                    None => RemoteConnectionDisposition::Reconnect,
                }
            }
            _ => RemoteConnectionDisposition::Fatal,
        },
        RemoteMessage::TerminalResetState(reset) => {
            let mut remote = shared.remote_grid.lock().expect("remote grid");
            let Some(remote) = remote.as_mut() else {
                return RemoteConnectionDisposition::Fatal;
            };
            if !remote.reset_required
                || remote.reset_staged.is_some()
                || reset.incarnation != client.incarnation()
                || remote.reset_committed.as_ref().is_some_and(|old| {
                    reset.generation < old.generation
                        || (reset.generation == old.generation
                            && reset.output_offset != old.output_offset)
                })
            {
                return RemoteConnectionDisposition::Fatal;
            }
            remote.reset_staged = Some(reset);
            RemoteConnectionDisposition::Continue
        }
        RemoteMessage::FullSnapshot(snapshot) => {
            // A snapshot is authoritative on its own and supersedes a resume.
            resume.accepted = None;
            if apply_remote_snapshot(shared, engine, client, manifest_id, last_eval_seq, snapshot)
                .is_err()
            {
                RemoteConnectionDisposition::Fatal
            } else {
                RemoteConnectionDisposition::Continue
            }
        }
        RemoteMessage::GridDelta(delta) if resume.accepted.is_some() => {
            let base = resume.accepted.take().expect("checked");
            if apply_remote_resume(shared, engine, manifest_id, last_eval_seq, base, delta).is_err()
            {
                // The next Hello offers the mirror as it stands, or reseeds.
                diri_telemetry::count("remote.delta_gaps", 1);
                RemoteConnectionDisposition::Reconnect
            } else {
                RemoteConnectionDisposition::Continue
            }
        }
        RemoteMessage::GridDelta(delta) => {
            if apply_remote_delta(shared, delta).is_err() {
                // A gap is recoverable: the next Hello always reseeds with a
                // full authoritative snapshot.
                diri_telemetry::count("remote.delta_gaps", 1);
                RemoteConnectionDisposition::Reconnect
            } else {
                RemoteConnectionDisposition::Continue
            }
        }
        RemoteMessage::ControlGranted(granted) => {
            if client
                .grant_control(generation, granted.controller_epoch)
                .is_err()
            {
                RemoteConnectionDisposition::Reconnect
            } else {
                // Every attach tells a `query-replies-v1` Holder the colors
                // it is painted with; it may have restarted or missed a change.
                if let Some(palette) = terminal_palette() {
                    let _ = client.send_palette(palette);
                }
                RemoteConnectionDisposition::Continue
            }
        }
        RemoteMessage::ControlRevoked(_) => {
            if !shared.remote_stopping.load(Ordering::SeqCst) {
                diri_telemetry::warn_event!(
                    "remote.control_revoked",
                    session = diri_telemetry::id(&shared.id),
                );
            }
            RemoteConnectionDisposition::Reconnect
        }
        RemoteMessage::ProcessExit(exit) => {
            record_remote_exit(shared, exit);
            RemoteConnectionDisposition::Exited
        }
        RemoteMessage::ScrollbackResponse(response) => {
            client.complete_scrollback(response);
            RemoteConnectionDisposition::Continue
        }
        RemoteMessage::ImageResponse(response) if client.supports_inline_images() => {
            client.complete_image(response);
            RemoteConnectionDisposition::Continue
        }
        RemoteMessage::Error(error) => {
            diri_telemetry::error_event!(
                "remote.helper_error",
                session = diri_telemetry::id(&shared.id),
                code = diri_telemetry::id(&error.code),
                fatal = error.fatal,
            );
            if error.fatal {
                RemoteConnectionDisposition::Fatal
            } else {
                RemoteConnectionDisposition::Continue
            }
        }
        RemoteMessage::InputModes(modes) => {
            let mut remote = shared.remote_grid.lock().expect("remote grid");
            let Some(remote) = remote.as_mut() else {
                return RemoteConnectionDisposition::Fatal;
            };
            if !remote.keyboard.required
                || remote
                    .keyboard
                    .staged
                    .is_some_and(|old| old.sequence >= modes.sequence)
            {
                return RemoteConnectionDisposition::Fatal;
            }
            remote.keyboard.staged = Some(modes);
            RemoteConnectionDisposition::Continue
        }
        RemoteMessage::ForegroundProcess(foreground) => {
            apply_foreground_sample(
                shared,
                manifest_id,
                shared.child_pid.load(Ordering::SeqCst),
                foreground.pid,
                SampleHost::Remote,
            );
            RemoteConnectionDisposition::Continue
        }
        _ => RemoteConnectionDisposition::Fatal,
    }
}

#[allow(clippy::too_many_arguments)]
fn apply_remote_output(
    shared: &Shared,
    engine: &ManifestEngine,
    manifest_id: &str,
    last_eval_seq: &mut u64,
    offset: u64,
    bytes: &[u8],
    replaying: bool,
    client: Option<&RemoteSessionClient>,
) -> Option<u64> {
    let expected = shared.remote_output_offset.load(Ordering::SeqCst);
    let end = offset.saturating_add(bytes.len() as u64);
    let bytes = match reconcile_output_frame(expected, offset, bytes.len()) {
        OutputFrameAction::Feed => bytes,
        OutputFrameAction::FeedSuffix { drop_leading } => &bytes[drop_leading..],
        OutputFrameAction::Skip => return Some(expected),
        // Replay is bounded by the Holder. If older bytes have already fallen
        // out of that bound, the FullSnapshot queued after ReplayEnd is the
        // authoritative recovery. A gap in the live stream instead means the
        // connection must be reseeded before more output is consumed.
        OutputFrameAction::Gap { .. } if replaying => bytes,
        OutputFrameAction::Gap { .. } => return None,
    };
    if bytes.is_empty() {
        return Some(expected);
    }
    shared.remote_output_offset.store(end, Ordering::SeqCst);
    let _ = shared.log.lock().expect("log").append(bytes);
    let observation = (!replaying).then(|| {
        let mut screen = shared.screen.lock().expect("screen");
        screen.feed(bytes);
        if screen.has_notifications() {
            shared.bump_state_version();
        }
        if screen.take_bell() {
            shared.bell.store(true, Ordering::Release);
            shared.wake_state_watcher();
        }
        // The Holder answers its program's queries from its own emulator;
        // this mirror's would otherwise pile up unread for the session's
        // lifetime. A Holder from before `query-replies-v1` leaves the
        // `OSC 7501` support query to the Engine, which answers it here, a
        // round trip late; a newer one answers it in stream order itself.
        let replies = screen.take_replies();
        let queries = if client.is_some_and(|client| client.holder_answers_queries()) {
            0
        } else {
            program_status_queries(&replies)
        };
        let observation =
            evaluate_if_screen_changed(shared, &mut screen, engine, manifest_id, last_eval_seq);
        (observation, queries)
    });
    let (observation, queries) = observation.unwrap_or((None, 0));
    if let Some(client) = client {
        for _ in 0..queries {
            // Live output only, never a replay: the program asked just now.
            if client
                .write(diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY)
                .is_err()
            {
                break;
            }
        }
    }
    let now = SystemTime::now();
    let mut reducer = shared.reducer.lock().expect("reducer");
    if !replaying {
        let outcome = reducer.reduce(StatusSignal::PtyOutputActivity, now);
        apply(shared, &outcome);
    }
    reduce_program_status(shared, &mut reducer, now);
    if let Some(observation) = observation {
        let outcome = reducer.reduce(StatusSignal::Screen(observation), now);
        drop(reducer);
        apply(shared, &outcome);
    }
    Some(end)
}

fn apply_remote_snapshot(
    shared: &Shared,
    engine: &ManifestEngine,
    client: &RemoteSessionClient,
    manifest_id: &str,
    last_eval_seq: &mut u64,
    snapshot: FullSnapshot,
) -> std::io::Result<()> {
    {
        let mut remote = shared.remote_grid.lock().expect("remote grid");
        let remote = remote
            .as_mut()
            .ok_or_else(|| std::io::Error::other("remote grid state is unavailable"))?;
        let reset = remote.reset_staged.take();
        if remote.reset_required
            && reset
                .as_ref()
                .is_none_or(|reset| reset.sequence != snapshot.sequence)
        {
            return Err(std::io::Error::other(
                "full snapshot reset boundary is missing or mismatched",
            ));
        }
        let reset_changed = reset.as_ref().is_some_and(|reset| {
            reset.generation != 0
                && remote
                    .reset_committed
                    .as_ref()
                    .is_none_or(|old| old.generation != reset.generation)
        });
        let keyboard = remote.keyboard.state_for(snapshot.sequence)?;
        remote
            .mirror
            .apply_snapshot(
                snapshot.sequence,
                &snapshot.grid,
                snapshot.alt_screen,
                snapshot.bracketed_paste,
                snapshot.mouse,
            )
            .map_err(std::io::Error::other)?;
        remote.keyboard.commit(keyboard);
        if reset_changed {
            shared.screen.lock().expect("screen").reset();
            client.observe_terminal_reset(reset.as_ref().expect("changed reset").generation);
            shared.bump_state_version();
        }
        remote.reset_committed = reset.or_else(|| remote.reset_committed.clone());
        remote.revision = remote.revision.saturating_add(1);
        remote.pending = Some(snapshot.grid.clone());
    }
    // Live before anything shows the seed: a reader that sees this grid must
    // also see its keyboard state, which is withheld while not Connected.
    set_remote_connection(shared, diri_proto::RemoteConnectionState::Connected);
    shared.grid_wake.notify();
    restore_remote_status_screen(
        shared,
        engine,
        manifest_id,
        last_eval_seq,
        &snapshot.grid,
        snapshot.alt_screen,
        snapshot.bracketed_paste,
        snapshot.mouse,
    )
}

/// Applies the delta that answers an accepted `grid-resume-v1` attach. The
/// display receives it as an ordinary delta: rows the client already shows
/// are not repainted and a selection over them survives the reconnect.
fn apply_remote_resume(
    shared: &Shared,
    engine: &ManifestEngine,
    manifest_id: &str,
    last_eval_seq: &mut u64,
    base: u64,
    delta: GridDelta,
) -> std::io::Result<()> {
    let full = {
        let mut remote = shared.remote_grid.lock().expect("remote grid");
        let remote = remote
            .as_mut()
            .ok_or_else(|| std::io::Error::other("remote grid state is unavailable"))?;
        let keyboard = remote.keyboard.state_for(delta.sequence)?;
        remote
            .mirror
            .apply_resumed_delta(
                base,
                delta.sequence,
                &delta.grid,
                delta.alt_screen,
                delta.bracketed_paste,
                delta.mouse,
            )
            .map_err(std::io::Error::other)?;
        remote.keyboard.commit(keyboard);
        remote.revision = remote.revision.saturating_add(1);
        let full = remote
            .mirror
            .full_update()
            .ok_or_else(|| std::io::Error::other("resumed remote grid is incomplete"))?;
        remote.pending = if remote.pending.is_some() {
            Some(full.clone())
        } else {
            Some(delta.grid)
        };
        full
    };
    set_remote_connection(shared, diri_proto::RemoteConnectionState::Connected);
    shared.grid_wake.notify();
    // Replayed output was logged, not parsed: seed the status screen from the
    // resumed grid exactly as a snapshot would.
    restore_remote_status_screen(
        shared,
        engine,
        manifest_id,
        last_eval_seq,
        &full,
        delta.alt_screen,
        delta.bracketed_paste,
        delta.mouse,
    )
}

#[allow(clippy::too_many_arguments)]
fn restore_remote_status_screen(
    shared: &Shared,
    engine: &ManifestEngine,
    manifest_id: &str,
    last_eval_seq: &mut u64,
    grid: &diri_proto::grid::GridUpdate,
    alt_screen: bool,
    bracketed_paste: bool,
    mouse: diri_proto::terminal::MouseModes,
) -> std::io::Result<()> {
    let observation = {
        let mut screen = shared.screen.lock().expect("screen");
        screen.resize(usize::from(grid.cols), usize::from(grid.rows));
        if !screen.restore(
            // A remote seed carries only the visible grid; scrollback is
            // fetched on demand through `Scroll`, never replayed here.
            &[],
            grid,
            alt_screen,
            bracketed_paste,
            mouse,
        ) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "remote terminal snapshot could not be restored",
            ));
        }
        evaluate_if_screen_changed(shared, &mut screen, engine, manifest_id, last_eval_seq)
    };
    let mut reducer = shared.reducer.lock().expect("reducer");
    reduce_program_status(shared, &mut reducer, SystemTime::now());
    if let Some(observation) = observation {
        let outcome = reducer.reduce(StatusSignal::Screen(observation), SystemTime::now());
        apply(shared, &outcome);
    }
    Ok(())
}

fn apply_remote_delta(shared: &Shared, delta: GridDelta) -> std::io::Result<()> {
    {
        let mut remote = shared.remote_grid.lock().expect("remote grid");
        let remote = remote
            .as_mut()
            .ok_or_else(|| std::io::Error::other("remote grid state is unavailable"))?;
        let keyboard = remote.keyboard.state_for(delta.sequence)?;
        remote
            .mirror
            .apply_delta(
                delta.sequence,
                &delta.grid,
                delta.alt_screen,
                delta.bracketed_paste,
                delta.mouse,
            )
            .map_err(std::io::Error::other)?;
        remote.keyboard.commit(keyboard);
        remote.revision = remote.revision.saturating_add(1);
        remote.pending = if remote.pending.is_some() {
            remote.mirror.full_update()
        } else {
            Some(delta.grid)
        };
    }
    shared.grid_wake.notify();
    Ok(())
}

/// Seeds an adopted session from its persisted record when attention state
/// did not already seed it. The reducer and the published status take the
/// seed together, under the reducer lock, so a later signal moves the
/// reducer from the status the user sees, not from a stale `Starting`.
fn seed_adopted_status(
    shared: &Shared,
    status: SessionStatus,
    needs_input: Option<NeedsInputDetail>,
) {
    let mut reducer = shared.reducer.lock().expect("reducer");
    if reducer
        .attention_state()
        .is_some_and(|state| state.sequence != 0)
    {
        return;
    }
    if !reducer.seed(&status, needs_input.as_ref()) {
        return;
    }
    *shared.status.lock().expect("status") = status;
    *shared.needs_input.lock().expect("needs input") = needs_input;
}

fn set_remote_connection(shared: &Shared, state: diri_proto::RemoteConnectionState) {
    // Reuse the existing mirror lock only at lifecycle transitions. Silent
    // sessions create no timer, new SSH operation, or repeated status event.
    let (changed, keyboard_changed) = {
        let mut remote = shared.remote_grid.lock().expect("remote grid");
        if let Some(remote) = remote.as_mut()
            && remote.connection.state != state
            // An exit is final; a Bridge closing after it is no reconnect.
            && !(remote.connection.state == diri_proto::RemoteConnectionState::Exited
                && state == diri_proto::RemoteConnectionState::Reconnecting)
        {
            let event = |kind| {
                diri_telemetry::record(
                    kind,
                    if state == diri_proto::RemoteConnectionState::Failed {
                        diri_telemetry::Severity::Incident
                    } else {
                        diri_telemetry::Severity::Info
                    },
                    vec![
                        ("session", diri_telemetry::id(&shared.id).into()),
                        (
                            "from",
                            crate::telemetry::remote_state_name(remote.connection.state).into(),
                        ),
                        ("to", crate::telemetry::remote_state_name(state).into()),
                    ],
                );
            };
            if diri_telemetry::is_enabled() {
                event("remote.connection");
            }
            let keyboard_changed = state != diri_proto::RemoteConnectionState::Connected
                && remote.keyboard.committed.is_some();
            if state != diri_proto::RemoteConnectionState::Connected {
                // Retain the last image, but never encode new input from modes
                // observed before transport loss. A new validated seed restores them.
                remote.keyboard.committed = None;
                remote.keyboard.staged = None;
            }
            remote.connection = diri_proto::RemoteConnection {
                state,
                since: diri_proto::DateMillis::from(SystemTime::now()),
            };
            (true, keyboard_changed)
        } else {
            (false, false)
        }
    };
    if changed {
        shared.bump_state_version();
    }
    if keyboard_changed {
        shared.grid_wake.notify();
    }
}

fn record_remote_exit(shared: &Shared, exit: ProcessExit) {
    let local = match (exit.code, exit.signal) {
        (_, Some(signal)) => Exit::Signal(signal),
        (Some(code), None) => Exit::Code(code),
        (None, None) => Exit::Code(-1),
    };
    conclude_exit(shared, Some(local), (exit.code, exit.signal), false);
    set_remote_connection(shared, diri_proto::RemoteConnectionState::Exited);
    record_exit_telemetry(shared);
}

fn mark_remote_transport_failed(shared: &Shared) {
    let outcome = shared
        .reducer
        .lock()
        .expect("reducer")
        .reduce(StatusSignal::TransportUnavailable, SystemTime::now());
    apply(shared, &outcome);
    *shared.needs_input.lock().expect("needs input") = None;
    set_remote_connection(shared, diri_proto::RemoteConnectionState::Failed);
    // The last PID/grid remain observable. Neither transport failure nor an
    // uncertain write supplies an Agent exit code or permission to replay input.
}

const REMOTE_RECONNECT_MIN: Duration = Duration::from_millis(50);
/// Ceiling while a Holder answered recently: a dropped link comes back fast.
const REMOTE_RECONNECT_MAX: Duration = Duration::from_secs(2);
/// Ceiling once that many attempts in a row never reached the Holder.
const REMOTE_UNREACHABLE_MAX: Duration = Duration::from_secs(30);
const REMOTE_UNREACHABLE_ATTEMPTS: u32 = 8;

fn next_remote_reconnect_delay(current: Duration, unreachable: u32) -> Duration {
    let ceiling = if unreachable >= REMOTE_UNREACHABLE_ATTEMPTS {
        REMOTE_UNREACHABLE_MAX
    } else {
        REMOTE_RECONNECT_MAX
    };
    (current * 2).min(ceiling)
}

/// Whether the current Bridge reached a live Holder: a snapshot or an
/// accepted resume marks the mirror Connected.
fn remote_connected(shared: &Shared) -> bool {
    shared
        .remote_grid
        .lock()
        .expect("remote grid")
        .as_ref()
        .is_some_and(|remote| {
            remote.connection.state == diri_proto::RemoteConnectionState::Connected
        })
}

/// A lost Bridge is a reconnect, unless the session already ended or is
/// stopping: an exit recorded by a racing stop must not flip back.
fn set_remote_reconnecting(shared: &Shared) {
    if shared.stop.load(Ordering::SeqCst) || shared.exited.load(Ordering::SeqCst) {
        return;
    }
    set_remote_connection(shared, diri_proto::RemoteConnectionState::Reconnecting);
}

fn wait_for_remote_retry(shared: &Shared, duration: Duration) {
    let deadline = Instant::now() + duration;
    while !shared.stop.load(Ordering::SeqCst) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// The read/evaluate/reduce loop.
///
/// Waits on the terminal with a timeout rather than blocking in `read`. Two
/// reasons, both of which a blocking read got wrong: the debounce timers must
/// keep advancing while the child is *quiet* — that is exactly when staleness
/// and idle confirmation matter — and a blocking read cannot be interrupted, so
/// stopping a session would hang until the child happened to say something.
fn pump(
    shared: Arc<Shared>,
    engine: Arc<ManifestEngine>,
    pty: Arc<Mutex<Pty>>,
    mut reader: crate::pty::PtyStream,
    manifest_id: String,
) {
    // 64 KiB, matching the held pump: every read may trigger an evaluation,
    // so a small buffer multiplies per-chunk costs on burst output.
    let mut buffer = [0u8; 64 << 10];
    let mut last_tick = SystemTime::now();
    let mut last_eval_seq = 0u64;
    let mut last_scan_at = None;
    let mut last_scan_seq = 0u64;
    let fd = reader.as_raw_io();

    loop {
        if shared.stop.load(Ordering::SeqCst) {
            break;
        }
        scan_artifacts_if_due(&shared, &mut last_scan_at, &mut last_scan_seq);

        // Wait for output, but never longer than a tick. Output interrupts the
        // wait immediately, so the idle tick only slows reducer timers — which
        // are no-ops outside Working anyway.
        let mut poll_fd = diri_platform::poll::PollFd {
            fd,
            events: diri_platform::poll::POLLIN,
            revents: 0,
        };
        // SAFETY: one initialized pollfd, a millisecond timeout.
        let ready = unsafe {
            diri_platform::poll::poll(&mut poll_fd, 1, shared.quiet_tick().as_millis() as i32)
        };
        if ready < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        let hung_up =
            poll_fd.revents & (diri_platform::poll::POLLHUP | diri_platform::poll::POLLERR) != 0;
        let readable = poll_fd.revents & diri_platform::poll::POLLIN != 0;

        let read_result = if readable || hung_up {
            reader.read(&mut buffer)
        } else {
            Ok(usize::MAX) // nothing to read; fall through to the tick
        };

        match read_result {
            Ok(usize::MAX) => {}
            Ok(0) => break, // the child closed the terminal
            Ok(n) => {
                shared.grid_wake.note_output_for_telemetry();
                let closed = feed_output_batch(&shared, &mut reader, &mut buffer, n);
                // The batch is as whole as it will get; it publishes below.
                shared.awaiting_redraw.store(false, Ordering::SeqCst);
                // One detection pass per batch, not per read: the reducer
                // discards observations it has already judged anyway.
                let (observation, replies) = {
                    let mut screen = shared.screen.lock().expect("screen");
                    let replies = screen.take_replies();
                    (
                        evaluate_if_screen_changed(
                            &shared,
                            &mut screen,
                            &engine,
                            &manifest_id,
                            &mut last_eval_seq,
                        ),
                        replies,
                    )
                };
                // Answers to the child's queries go back before anything else
                // is published: it is blocked reading them.
                if !replies.is_empty() {
                    use std::io::Write;
                    if let Ok(mut writer) = pty.lock().expect("pty").writer() {
                        let _ = writer.write_all(&replies);
                        let _ = writer.flush();
                    }
                }
                // A password prompt is printed beside the termios change that
                // hides its answer, so output is when the answer can differ.
                // Sampled before the wake so one publication carries both.
                let reading_secret = pty.lock().is_ok_and(|pty| pty.secret_input());
                record_secret_input(&shared, reading_secret);
                shared.grid_wake.notify();

                let now = SystemTime::now();
                let mut reducer = shared.reducer.lock().expect("reducer");
                let outcome = reducer.reduce(StatusSignal::PtyOutputActivity, now);
                apply(&shared, &outcome);
                reduce_program_status(&shared, &mut reducer, now);
                if let Some(observation) = observation {
                    let outcome = reducer.reduce(StatusSignal::Screen(observation), now);
                    drop(reducer);
                    apply(&shared, &outcome);
                }
                if closed {
                    break;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }

        release_stalled_sync(&shared);

        // Ticks drive the debounce timers even when the child is quiet.
        if last_tick.elapsed().unwrap_or_default() >= TICK_INTERVAL {
            last_tick = SystemTime::now();
            let outcome = shared
                .reducer
                .lock()
                .expect("reducer")
                .reduce(StatusSignal::Tick, last_tick);
            apply(&shared, &outcome);
            expire_stale_progress(&shared);
            // Sample from the PTY owner, not `reader`: `tcgetpgrp` on the
            // live read fd can swallow canonical-mode input.
            if manifest_id == "shell" {
                let pgid = pty.lock().ok().and_then(|pty| pty.foreground_pgid());
                apply_foreground_sample(
                    &shared,
                    &manifest_id,
                    shared.child_pid.load(Ordering::SeqCst),
                    pgid,
                    SampleHost::Local,
                );
            }
            // Echo is usually restored just after the newline that ends a
            // password, with no output to mark it; the tick this loop already
            // takes is what notices.
            let reading_secret = pty.lock().is_ok_and(|pty| pty.secret_input());
            record_secret_input(&shared, reading_secret);
            probe_direct_line_wait(&shared, &pty);
        }
    }

    // The stream ended: reap the child and record how it died.
    let exit = reap_direct(&shared, &pty, &mut reader, &mut buffer);
    let interrupted = interrupted_exit(&shared, exit);
    conclude_exit(&shared, exit, exit_facts(exit), interrupted);
    record_exit_telemetry(&shared);
    let _ = shared.log.lock().expect("log").flush();
}

/// Stops a directly owned child: SIGTERM, then SIGKILL after `grace`.
///
/// The PTY lock is taken only for each signal and each reap attempt, never
/// across the wait. The pump needs that lock after every batch of output, and
/// on macOS a dying session leader is not reapable until the pump has read
/// what it left in the terminal: holding the lock while waiting for the exit
/// made the two wait on each other forever, under the Registry lock (#461).
fn terminate_direct(pty: &Mutex<Pty>, grace: Duration) -> std::io::Result<Exit> {
    let wait = |timeout: Duration| -> std::io::Result<Option<Exit>> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Some(exit) = pty.lock().expect("pty").try_wait()? {
                return Ok(Some(exit));
            }
            if Instant::now() >= deadline {
                return Ok(None);
            }
            std::thread::sleep(crate::pty::REAP_POLL_INTERVAL);
        }
    };
    pty.lock()
        .expect("pty")
        .kill_group(diri_platform::signals::SIGTERM)?;
    if let Some(exit) = wait(grace)? {
        return Ok(exit);
    }
    pty.lock()
        .expect("pty")
        .kill_group(diri_platform::signals::SIGKILL)?;
    wait(crate::pty::KILL_REAP_TIMEOUT)?.ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "the Agent did not exit after SIGKILL; the session remains tracked",
        )
    })
}

/// Reaps the direct child once the pump has left its loop.
///
/// The pump is the terminal's only reader, so it keeps reading (and
/// discarding) here: a child killed mid-output cannot finish exiting on macOS
/// until its output has been read. The PTY lock is held only per attempt, so
/// `terminate` can still signal a child that closed its terminal and lived on.
/// A stopped session gives up after [`crate::pty::KILL_REAP_TIMEOUT`] instead
/// of pinning the thread that joins this pump.
fn reap_direct(
    shared: &Shared,
    pty: &Mutex<Pty>,
    reader: &mut crate::pty::PtyStream,
    scratch: &mut [u8],
) -> Option<Exit> {
    let started = Instant::now();
    let mut stopped_at = None;
    let mut open = true;
    loop {
        if let Some(exit) = pty.lock().expect("pty").try_wait().ok()? {
            return Some(exit);
        }
        if shared.stop.load(Ordering::SeqCst)
            && stopped_at.get_or_insert_with(Instant::now).elapsed()
                >= crate::pty::KILL_REAP_TIMEOUT
        {
            return None;
        }
        // Prompt while an exit is imminent, then no more than a slow tick for
        // a child that outlives its terminal.
        let step = if started.elapsed() < Duration::from_secs(1) {
            crate::pty::REAP_POLL_INTERVAL
        } else {
            TICK_INTERVAL
        };
        if !open {
            std::thread::sleep(step);
            continue;
        }
        open = match reader.wait_readable(step) {
            Ok(true) => {
                use std::io::Read;
                match reader.read(scratch) {
                    Ok(0) => false,
                    Ok(_) => true,
                    Err(error) => matches!(
                        error.kind(),
                        std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock
                    ),
                }
            }
            Ok(false) => true,
            Err(error) => error.kind() == std::io::ErrorKind::Interrupted,
        };
    }
}

/// Why a held pump is holding a batch back instead of publishing it.
///
/// The held counterpart of [`feed_output_batch`]'s settle, with the same
/// budgets. A TUI that clears on resize (Cursor, any Ink app) writes the clear
/// at once and the redraw a frame or two later, and the redraw itself can be
/// the whole conversation, many reads long. Publishing on the first quiet
/// poll put a blank pane on screen for every resize; publishing on the batch
/// ceiling, already spent waiting for the redraw, put its first read on
/// screen scrolled to the wrong place.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RepaintHold {
    /// The screen holds less than the last published frame and its redraw
    /// has not started. Quiet does not end this; only content or the
    /// deadline does.
    Erased(Instant),
    /// Content is back after a full clear, but the rest of the rewrite may
    /// still be on its way. The first quiet poll publishes it.
    Redrawing(Instant),
}

impl RepaintHold {
    fn until(self) -> Instant {
        match self {
            Self::Erased(until) | Self::Redrawing(until) => until,
        }
    }
}

/// What the pending batch is waiting for after taking the screen from
/// `filled_before` to `filled_after` cells, if anything.
///
/// A blank screen gets [`blank_repaint_ceiling`] from when it first went
/// blank, and so does the rewrite that follows it; a screen that only lost
/// some content gets [`OUTPUT_REPAINT_CEILING`] from when the batch opened.
/// A closed synchronized update is a whole frame by its own declaration, and
/// a line edit (`line_edit`: only the visible cursor's row lost cells, see
/// [`HeadlessScreen::lost_cells_only_on_cursor_row`]) has no redraw to wait
/// for: a backspace or a progress line rewritten shorter is batched like
/// output that adds.
fn repaint_hold(
    blank_since: &mut Option<Instant>,
    batch_started: Instant,
    filled_before: usize,
    filled_after: usize,
    complete: bool,
    line_edit: bool,
    now: Instant,
) -> Option<RepaintHold> {
    if complete || line_edit {
        *blank_since = None;
        return None;
    }
    if filled_after == 0 && filled_before != 0 {
        // Anchored to the first blank write, so a run of them cannot extend
        // the grace.
        let since = *blank_since.get_or_insert(now);
        return Some(RepaintHold::Erased(since + blank_repaint_ceiling()));
    }
    if let Some(since) = *blank_since {
        return Some(RepaintHold::Redrawing(since + blank_repaint_ceiling()));
    }
    (filled_after < filled_before)
        .then(|| RepaintHold::Erased(batch_started + OUTPUT_REPAINT_CEILING))
}

/// Feeds one batch of PTY output: the read the caller already made, plus every
/// continuation that arrives before the batch settles.
///
/// The point of the batch is that the caller publishes the grid *once*, after
/// it returns. A repaint the child split across several writes therefore
/// reaches attached clients as one frame instead of as an erase followed by a
/// redraw, which is what a pane paints as a flicker. See [`OUTPUT_SETTLE`].
///
/// The screen lock is released between chunks so the grid can still be read
/// mid-batch, which is safe because nothing wakes a reader until the caller
/// publishes.
///
/// Returns true when the child closed the terminal.
fn feed_output_batch(
    shared: &Shared,
    reader: &mut crate::pty::PtyStream,
    buffer: &mut [u8],
    first: usize,
) -> bool {
    let started_at = Instant::now();
    let batch_deadline = started_at + OUTPUT_BATCH_CEILING;
    let repaint_deadline = started_at + OUTPUT_REPAINT_CEILING;
    let blank_ceiling = blank_repaint_ceiling();
    let mut count = first;
    let mut total = 0usize;
    let mut filled_before = None;
    // When the screen first went blank, which is when its redraw budget
    // starts. Anchoring this to `started_at` instead would spend part of the
    // budget on whatever the batch did before the erase arrived, so a busy
    // session gets a shorter grace than an idle one and publishes the flash
    // this batching exists to prevent.
    let mut blank_since: Option<Instant> = None;
    loop {
        {
            let mut log = shared.log.lock().expect("log");
            // A failed disk write must not stop the session: the child is
            // still running and its status still matters.
            let _ = log.append(&buffer[..count]);
        }
        let (mid_repaint, blank_repaint) = {
            let mut screen = shared.screen.lock().expect("screen");
            let before = *filled_before.get_or_insert_with(|| {
                screen.mark_row_baseline();
                screen.filled_cells()
            });
            let synchronized = screen.synchronized_updates_completed();
            screen.feed(&buffer[..count]);
            if screen.has_notifications() {
                shared.bump_state_version();
            }
            if screen.take_bell() {
                shared.bell.store(true, Ordering::Release);
                shared.wake_state_watcher();
            }
            if let Some(status) = screen.take_agent_exit() {
                note_agent_exit(shared, status, &mut screen);
            }
            let after = screen.filled_cells();
            // A closed synchronized update is a whole frame, however much
            // it erased, and so is a line edit: nothing is left to wait for.
            let whole = (screen.synchronized_updates_completed() != synchronized
                && !screen.in_synchronized_update())
                || (after < before && screen.lost_cells_only_on_cursor_row());
            shared
                .awaiting_redraw
                .store(!whole && after < before, Ordering::SeqCst);
            (
                !whole && after < before,
                !whole && after == 0 && before != 0,
            )
        };
        total += count;

        // A screen that recovered content is no longer mid-erase; a later
        // erase in the same batch starts its own budget.
        if !blank_repaint {
            blank_since = None;
        }

        let deadline = if blank_repaint {
            *blank_since.get_or_insert_with(Instant::now) + blank_ceiling
        } else if mid_repaint {
            repaint_deadline
        } else {
            batch_deadline
        };
        let remaining = deadline.saturating_duration_since(Instant::now());
        if total >= OUTPUT_BATCH_BYTES || remaining.is_zero() {
            return false;
        }
        // Bytes already queued are always folded in — that costs nothing and
        // is what a terminal emulator's reader does. Waiting for bytes that
        // have not arrived is reserved for a screen that currently holds less
        // than it did when the batch opened, which is a repaint caught between
        // its erase and its redraw. An echo, which only adds, never waits.
        let settle = if blank_repaint {
            // A full erase is the most destructive intermediate frame. Give
            // its redraw the entire bounded grace period instead of falling
            // through the ordinary 16 ms partial-repaint settle window.
            remaining
        } else if mid_repaint {
            OUTPUT_SETTLE
        } else {
            Duration::ZERO
        };
        if !matches!(reader.wait_readable(remaining.min(settle)), Ok(true)) {
            return false;
        }
        count = match reader.read(buffer) {
            Ok(0) => return true, // the child closed the terminal
            Ok(next) => next,
            // Ending the batch here is safe: the caller polls again straight
            // away and picks the rest up.
            Err(_) => return false,
        };
    }
}

/// Publishes a synchronized update the child opened and never closed.
///
/// Cheap enough to run every loop iteration: it is an `Option<Instant>` test
/// unless an update is actually overdue.
fn release_stalled_sync(shared: &Shared) {
    if shared.screen.lock().expect("screen").flush_expired_sync() {
        shared.grid_wake.notify();
    }
}

/// Publishes the screen's latest `OSC 9;4` report, if a new one arrived.
///
/// A build can report hundreds of times a second; the published value is a
/// whole percent, so only a change in state or percent bumps the session's
/// version and reaches the Registry. Repeats only refresh the staleness clock.
fn observe_progress(shared: &Shared, screen: &HeadlessScreen) {
    let reports = screen.progress_reports();
    let mut track = shared.progress.lock().expect("progress");
    if reports == track.reports_seen {
        return;
    }
    track.reports_seen = reports;
    track.reported_at = Some(Instant::now());
    let next = screen
        .progress()
        .and_then(|(state, percent)| progress_from(state, percent));
    if track.published != next {
        track.published = next;
        drop(track);
        shared.bump_state_version();
    }
}

/// ConEmu's `state;percent` as the protocol publishes it. State 0 clears.
fn progress_from(state: i64, percent: i64) -> Option<diri_proto::TerminalProgress> {
    use diri_proto::TerminalProgressState as State;
    let state = match state {
        1 => State::Normal,
        2 => State::Error,
        3 => State::Indeterminate,
        4 => State::Paused,
        _ => return None,
    };
    let percent = if state == State::Indeterminate {
        0
    } else {
        percent.clamp(0, 100) as u8
    };
    Some(diri_proto::TerminalProgress { state, percent })
}

/// The progress a session shows: a reporting program's record, else its
/// `OSC 9;4` progress, and nothing once it has exited.
fn shown_progress(shared: &Shared) -> Option<diri_proto::TerminalProgress> {
    // Taken one after the other: the program-status lock is a leaf.
    let program = shared
        .program_status
        .lock()
        .expect("program status")
        .progress();
    program
        .unwrap_or_else(|| shared.progress.lock().expect("progress").published)
        .filter(|_| !shared.exited.load(Ordering::SeqCst))
}

/// How many `OSC 7501` support queries a chunk of replies answers.
fn program_status_queries(replies: &[u8]) -> usize {
    let reply = diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY;
    replies
        .windows(reply.len())
        .filter(|window| *window == reply)
        .count()
}

/// Notes the screen's `OSC 7501` summary if a report changed it. The reducer
/// hears of it through [`reduce_program_status`], outside the screen lock.
fn observe_program_status(shared: &Shared, screen: &HeadlessScreen) {
    let generation = screen.program_status_generation();
    let mut track = shared.program_status.lock().expect("program status");
    if generation == track.generation_seen {
        return;
    }
    track.generation_seen = generation;
    let next = screen.program_status();
    if track.published == next {
        return;
    }
    let progress = track.progress();
    track.removal = screen.program_status_removal();
    track.published = next;
    track.unreduced = true;
    let progress_changed = track.progress() != progress;
    drop(track);
    if progress_changed {
        shared.bump_state_version();
    }
}

/// Hands the reducer a program-status change it has not seen. Called with
/// the reducer already locked, ahead of the screen observation from the same
/// output, so a program that just reported work silences the screen rules.
fn reduce_program_status(shared: &Shared, reducer: &mut StatusReducer, now: SystemTime) {
    let signal = {
        let mut track = shared.program_status.lock().expect("program status");
        if !std::mem::take(&mut track.unreduced) {
            return;
        }
        match (&track.published, track.removal) {
            (None, Some(reason)) => StatusSignal::ProgramStatusRemoved(reason),
            (report, _) => StatusSignal::ProgramStatus(report.clone()),
        }
    };
    if let StatusSignal::ProgramStatusRemoved(reason) = &signal {
        diri_telemetry::debug_event!(
            "session.program_status_removed",
            session = diri_telemetry::id(&shared.id),
            reason = reason.as_str(),
        );
    }
    let outcome = reducer.reduce(signal, now);
    apply(shared, &outcome);
}

/// The program a session's `OSC 7501` records described has ended: the
/// wrapped agent returned to its shell, or a shell's job left the foreground.
fn end_program_status(shared: &Shared, reason: diri_terminal_state::ProgramRemoval) {
    {
        let mut screen = shared.screen.lock().expect("screen");
        if !screen.end_program_status(reason) {
            return;
        }
        observe_program_status(shared, &screen);
    }
    let mut reducer = shared.reducer.lock().expect("reducer");
    reduce_program_status(shared, &mut reducer, SystemTime::now());
}

/// Clears progress a shell job owned once that job leaves the foreground.
/// `job` is the foreground process group while one runs, else `None`.
///
/// A job leaving the foreground is also its shell returning to the prompt,
/// which ends whatever it reported with `OSC 7501`.
fn progress_follows_job(shared: &Shared, job: Option<i32>) {
    let mut track = shared.progress.lock().expect("progress");
    let ended = track.job.is_some() && track.job != job;
    track.job = job;
    let cleared = ended && track.published.take().is_some();
    drop(track);
    if cleared {
        shared.bump_state_version();
    }
    if ended {
        end_program_status(shared, diri_terminal_state::ProgramRemoval::Foreground);
    }
}

/// Drops progress nobody has repeated for [`PROGRESS_STALE`], unless a shell
/// job that may still finish it is running. Called from each pump's tick.
fn expire_stale_progress(shared: &Shared) {
    let mut track = shared.progress.lock().expect("progress");
    let stale = track.published.is_some()
        && track.job.is_none()
        && track
            .reported_at
            .is_none_or(|at| at.elapsed() >= PROGRESS_STALE);
    if stale {
        track.published = None;
        drop(track);
        shared.bump_state_version();
    }
}

/// Runs manifest detection only when the visible screen actually changed.
///
/// `feed` is called per PTY chunk, but the reducer discards observations whose
/// `content_seq` it has already judged — previously *after* paying for a full
/// snapshot, two region clones, and the regex walk. `content_seq` also covers
/// the title (an OSC title change bumps it), so the title store rides the same
/// gate and only allocates when it moved.
fn evaluate_if_screen_changed(
    shared: &Shared,
    screen: &mut HeadlessScreen,
    engine: &ManifestEngine,
    manifest_id: &str,
    last_eval_seq: &mut u64,
) -> Option<crate::detect::ScreenObservation> {
    // Progress is not screen content: a report that moves only the percent
    // leaves `content_seq` where it was. Nor is a program's own status.
    observe_progress(shared, screen);
    observe_program_status(shared, screen);
    let seq = screen.content_seq();
    if seq == *last_eval_seq {
        return None;
    }
    *last_eval_seq = seq;
    {
        let title = screen.title();
        let mut stored = shared.title.lock().expect("title");
        if stored.as_deref() != title {
            // Claude animates the prefix of its OSC title. The Registry
            // strips that prefix from the record; raw title readers still
            // see each frame and detection still evaluates the whole screen.
            let record_may_change = manifest_id != "claude-code"
                || stored
                    .as_deref()
                    .and_then(crate::registry::agent_title_line)
                    != title.and_then(crate::registry::agent_title_line);
            *stored = title.map(str::to_owned);
            drop(stored);
            if record_may_change {
                shared.bump_state_version();
            }
        }
    }
    // A shell whose foreground program is a recognised Agent is read with
    // that Agent's rules; the reducer was lent to it at the same moment.
    // The name is kept beside the program, not read from the reducer, so a
    // pump holding the screen never waits on the reducer's lock.
    let lent = (manifest_id == "shell")
        .then(|| {
            shared
                .foreground
                .lock()
                .expect("foreground")
                .read_as
                .clone()
        })
        .flatten();
    engine.evaluate(&screen.snapshot(), lent.as_deref().unwrap_or(manifest_id))
}

/// The held-transport pump: tails the holder-owned output log.
///
/// The holder writes the log; this loop replays a bounded tail, then follows
/// new bytes — stripping exit markers before the emulator sees them, and
/// honoring only markers at or beyond `exit_marker_floor` (bytes below it
/// belong to prior incarnations of the session id). A holder that dies
/// *without* a marker is caught by a periodic liveness probe.
/// How long a held pump's output stream may wait for more of a pending,
/// non-destructive batch, given how long ago the batch opened and the last
/// publication went out.
///
/// The batch never outlives [`OUTPUT_BATCH_CEILING`]. Within it, once a
/// publication is due by the cadence, only [`OUTPUT_QUIET`] of silence is
/// asked for before the batch is published; until then the wait runs to
/// the moment the cadence allows the next one, so continuous output is still
/// published at most once per ceiling.
fn held_batch_wait(batch_age: Duration, since_published: Option<Duration>) -> Duration {
    let ceiling = OUTPUT_BATCH_CEILING.saturating_sub(batch_age);
    let cadence = since_published.map_or(Duration::ZERO, |since| {
        OUTPUT_BATCH_CEILING.saturating_sub(since)
    });
    ceiling.min(cadence.max(OUTPUT_QUIET))
}

fn pump_held(
    shared: Arc<Shared>,
    engine: Arc<ManifestEngine>,
    client: HolderClient,
    exit_marker_floor: u64,
    manifest_id: String,
    fresh: bool,
) {
    let replay_budget = replay_budget();
    let (checkpoint_path, offset, watcher, marker_buffer) = {
        let mut log = shared.log.lock().expect("log");
        log.refresh_from_disk();
        let checkpoint_path = crate::checkpoint::ScreenCheckpoint::path_for_log(log.path());
        let watcher = log_watch::LogWatcher::new(log.path());
        let tail = log.tail_offset();
        // A fresh-enough checkpoint seeds the emulator from a few KiB and
        // replay resumes at its offset. "Fresh enough" preserves the hard
        // startup-work bound: the remaining tail must fit the same budget a
        // cold replay would use, even if a checkpoint went stale during a
        // sustained output flood. Anything unusable is a cache miss.
        //
        // Bytes below `exit_marker_floor` were written by a prior incarnation
        // of this session id (a resume reuses the log). Neither a checkpoint
        // of that dead child nor a tail cut through its output may seed this
        // child's screen: the old frames start mid-sequence, at the old size,
        // and stay painted until the new child first clears. A checkpoint at
        // exactly the floor is the dead child's final screen; this child's
        // screen there is empty, which replaying from the floor reproduces.
        let restored = crate::checkpoint::ScreenCheckpoint::load(&checkpoint_path)
            .filter(|checkpoint| {
                checkpoint.log_offset > exit_marker_floor
                    && checkpoint.log_offset <= tail
                    && tail - checkpoint.log_offset <= replay_budget as u64
            })
            .filter(|checkpoint| {
                let mut screen = shared.screen.lock().expect("screen");
                if checkpoint
                    .keyboard_snapshot
                    .as_ref()
                    .is_some_and(|snapshot| !screen.can_restore_keyboard_snapshot(snapshot))
                {
                    return false;
                }
                let restored = screen.restore(
                    &checkpoint.history,
                    &checkpoint.grid,
                    checkpoint.alt_screen,
                    checkpoint.bracketed_paste,
                    checkpoint.mouse,
                );
                if restored {
                    shared
                        .keyboard_known
                        .store(checkpoint.keyboard.is_some(), Ordering::SeqCst);
                    if let Some(keyboard) = checkpoint.keyboard {
                        screen.restore_keyboard_state(keyboard);
                        // Written before keyboard snapshots, by an Engine
                        // whose parser never negotiated kitty flags: zero.
                        if checkpoint.keyboard_snapshot.is_none() {
                            screen.mark_keyboard_never_negotiated();
                        }
                    }
                    if let Some(snapshot) = &checkpoint.keyboard_snapshot {
                        let restored_keyboard = screen.restore_keyboard_snapshot(snapshot);
                        debug_assert!(restored_keyboard);
                    }
                    screen.restore_history_metadata(&checkpoint.history_metadata);
                }
                restored
            });
        match restored {
            Some(checkpoint) => (
                checkpoint_path,
                checkpoint.log_offset,
                watcher,
                checkpoint.marker_buffer,
            ),
            None => {
                let floor = exit_marker_floor.min(tail);
                // A child this Engine just launched has printed only what it
                // printed while the pump was starting, and all of it belongs
                // on its screen. The replay budget bounds the work of adopting
                // a session with a long past, which a fresh one does not have.
                let start = if fresh {
                    floor
                } else {
                    log.preferred_replay_start(replay_budget).max(floor)
                };
                // Replaying from this child's first byte sees every keyboard
                // mode it set, just as replaying a whole log from zero does.
                let whole_child = start == 0 || start == floor;
                shared.keyboard_known.store(whole_child, Ordering::SeqCst);
                if !whole_child {
                    shared
                        .screen
                        .lock()
                        .expect("screen")
                        .invalidate_keyboard_enhancements();
                }
                (checkpoint_path, start, watcher, Vec::new())
            }
        }
    };
    // The doorbell stays set across parks; the last turn clears it before
    // the kqueue it rings closes (see `held_turn`).
    if let Some(watcher) = &watcher {
        shared.pump_wake.set(watcher.wake_descriptor());
    }
    // Set at the end of a quiet pass that left nothing pending, so the next
    // wait parks without a deadline instead of ticking.
    let park_next = false;
    // Adoption can restore a checkpoint concurrently with a freshly attached
    // App. One event is cheap and guarantees a seed that raced the restore is
    // corrected without bringing back periodic grid polling.
    shared.grid_wake.notify();
    let last_checkpoint_key: Option<CheckpointKey> = None;
    // (first unsaved output, latest output) since the last checkpoint.
    let checkpoint_dirty_at: Option<(Instant, Instant)> = None;
    let last_liveness = Instant::now();
    // When this session's foreground group was last sampled, and when bytes
    // last moved in either direction; see `held_foreground_sample_due`.
    let last_foreground_sample: Option<Instant> = None;
    let last_activity: Option<Instant> = None;
    let last_interaction_seen = shared.last_interaction.load(Ordering::Relaxed);
    let last_eval_seq = 0u64;
    let last_eval_at: Option<Instant> = None;
    // Set when a chunk was fed without detection running, so the settle below
    // knows the screen still needs judging.
    let eval_dirty = false;
    let last_scan_at = None;
    let last_scan_seq = 0u64;
    let exit_status: Option<HolderExitStatus> = None;
    let interactive_qos = false;
    // Set while a repaint is being assembled across more than one log read.
    let publish_pending: Option<Instant> = None;
    // When output was last published, which paces the leading edge; see
    // [`OUTPUT_QUIET`].
    let last_published: Option<Instant> = None;
    // Filled cells when the pending batch opened, so an echo is judged
    // against the last published screen rather than the previous read.
    let batch_filled: Option<usize> = None;
    // Set while the pending batch is a repaint caught between its erase and
    // the end of its redraw; see [`RepaintHold`].
    let repaint: Option<RepaintHold> = None;
    // When the pending batch blanked the screen, which is when a blank
    // repaint's grace starts.
    let blank_since: Option<Instant> = None;
    // Until the tail is first caught up, bytes are history, not activity:
    // they must render, but not flip a quiet adopted session to Working.
    let replaying = true;
    // Everything already in the log when this pump attached. A query below it
    // was asked before we were here and has either been answered or outlived
    // its asker; a query above it came from the running child and is owed an
    // answer, even if the pump has not finished draining the tail yet.
    let replay_until = if fresh {
        // Output from this newly launched child is live even if it reached
        // disk before the Engine pump started. Startup queries need answers.
        exit_marker_floor
    } else {
        let mut log = shared.log.lock().expect("log");
        // Refreshed first: the handle may predate output the holder has
        // already written, and a stale tail here would answer queries that
        // belong to a previous incarnation.
        log.refresh_from_disk();
        log.tail_offset()
    };

    // Output arrives one of two ways. The log always holds every byte, and
    // tailing it is all an older holder supports — but the file is written
    // asynchronously, so a screen fed from it waits on the filesystem. A
    // subscription delivers the same bytes as the holder reads them, with the
    // log still underneath: the stream can end or be dropped at any moment,
    // and the loop just goes back to reading the file from the offset it had
    // reached.
    let live: Option<crate::holder::HolderOutputStream> = None;
    // An adopted Holder keeps the same executable for this session's life.
    // Remember a completed negative negotiation; otherwise every log wakeup
    // reconnects just to receive the same unsupported-operation response.
    // Transport errors remain retryable, as do interrupted supported streams.
    let output_stream_supported = true;
    // Reused across passes: a fresh allocation per pass would charge every
    // byte of output an allocation it does not need.
    let live_run: Vec<u8> = Vec::new();
    // Where the subscription's first frame sits. The holder is ahead of the
    // log by whatever it has read but not yet written, so the file has to be
    // followed up to this point before a frame can be consumed.
    let live_from: u64 = 0;
    // Set once the log has been read to its end, which is the only safe moment
    // to subscribe to a Holder that cannot resume.
    let drained = false;
    // Whether to subscribe without waiting for a drained log. A Holder that
    // resumes from our offset sends what we have not read yet itself, and
    // holds its PTY at our pace while we read it, so subscribing at once is
    // what keeps a flood from outrunning this pump. Cleared for a Holder that
    // cannot resume, and after a failed attempt, until the log next drains.
    let subscribe_eagerly = true;

    shared.held_pump.begin();
    let state = HeldPump {
        shared,
        engine,
        client,
        exit_marker_floor,
        manifest_id,
        checkpoint_path,
        replay_until,
        offset,
        watcher,
        marker_buffer,
        park_next,
        last_checkpoint_key,
        checkpoint_dirty_at,
        last_liveness,
        last_foreground_sample,
        last_activity,
        last_interaction_seen,
        last_eval_seq,
        last_eval_at,
        eval_dirty,
        last_scan_at,
        last_scan_seq,
        exit_status,
        interactive_qos,
        publish_pending,
        last_published,
        batch_filled,
        repaint,
        blank_since,
        replaying,
        live,
        output_stream_supported,
        live_run,
        live_from,
        drained,
        subscribe_eagerly,
        history_quiet: None,
        history_paged: false,
        park_for: IDLE_PARK,
    };
    run_held(Box::new(state), false);
}

/// Everything a held pump carries from one turn to the next: the locals of
/// its loop, moved out of the thread's stack when it parks.
///
/// A held pump with nothing pending used to sleep in `kevent` on its own
/// thread, so every idle session kept an Engine thread. It now hands its
/// kqueue to the shared reactor and the thread ends; the first event (a
/// frame, the subscription's hangup, the doorbell, or the backstop) starts
/// a thread that carries on with the same state. Exactly one thread runs a
/// pump at a time: only a wake starts the next, and only after the last has
/// let go of the state.
struct HeldPump {
    shared: Arc<Shared>,
    engine: Arc<ManifestEngine>,
    client: HolderClient,
    exit_marker_floor: u64,
    manifest_id: String,
    checkpoint_path: PathBuf,
    replay_until: u64,
    offset: u64,
    watcher: Option<log_watch::LogWatcher>,
    marker_buffer: Vec<u8>,
    park_next: bool,
    last_checkpoint_key: Option<CheckpointKey>,
    checkpoint_dirty_at: Option<(Instant, Instant)>,
    last_liveness: Instant,
    last_foreground_sample: Option<Instant>,
    last_activity: Option<Instant>,
    last_interaction_seen: u64,
    last_eval_seq: u64,
    last_eval_at: Option<Instant>,
    eval_dirty: bool,
    last_scan_at: Option<Instant>,
    last_scan_seq: u64,
    exit_status: Option<HolderExitStatus>,
    interactive_qos: bool,
    publish_pending: Option<Instant>,
    last_published: Option<Instant>,
    batch_filled: Option<usize>,
    repaint: Option<RepaintHold>,
    blank_since: Option<Instant>,
    replaying: bool,
    live: Option<crate::holder::HolderOutputStream>,
    output_stream_supported: bool,
    live_run: Vec<u8>,
    live_from: u64,
    drained: bool,
    subscribe_eagerly: bool,
    /// When history last went quiet (no output, no read) and the history
    /// read count then; `None` until the pump next parks after output.
    history_quiet: Option<(Instant, u64)>,
    /// Set once idle history has been paged out (or there was too little to
    /// page out), until the next output.
    history_paged: bool,
    /// How long the next park may last before the pump looks again: the
    /// backstop, or sooner when a page-out comes due first.
    park_for: Duration,
}

/// How a pump's turn on a thread ended.
enum HeldTurn {
    /// Nothing pending: the state waits for its kqueue to turn readable.
    Parked(Box<HeldPump>),
    /// The session exited or is no longer watched.
    Done,
}

/// Ends the pump's latch, unless the pump parked: on any other way out of
/// a turn, unwinding included, a join must not wait for it.
struct HeldPumpEnd<'a>(Option<&'a HeldPumpLatch>);

impl Drop for HeldPumpEnd<'_> {
    fn drop(&mut self) {
        if let Some(latch) = self.0 {
            latch.end();
        }
    }
}

/// Runs turns of a held pump until it parks on the reactor or ends.
fn run_held(mut state: Box<HeldPump>, mut resumed: bool) {
    let shared = Arc::clone(&state.shared);
    let mut ended = HeldPumpEnd(Some(&shared.held_pump));
    let mut may_park = held_park::available();
    loop {
        match held_turn(state, resumed, may_park) {
            HeldTurn::Done => return,
            HeldTurn::Parked(parked) => match held_park::park(parked) {
                Ok(()) => {
                    ended.0 = None;
                    return;
                }
                // The reactor would not take it: sleep on this thread, as
                // before pumps could park.
                Err(back) => {
                    state = back;
                    resumed = false;
                    may_park = false;
                }
            },
        }
    }
}

/// One turn of a held pump on the current thread.
fn held_turn(state: Box<HeldPump>, mut resumed: bool, may_park: bool) -> HeldTurn {
    let HeldPump {
        shared,
        engine,
        client,
        exit_marker_floor,
        manifest_id,
        checkpoint_path,
        replay_until,
        mut offset,
        mut watcher,
        mut marker_buffer,
        mut park_next,
        mut last_checkpoint_key,
        mut checkpoint_dirty_at,
        mut last_liveness,
        mut last_foreground_sample,
        mut last_activity,
        mut last_interaction_seen,
        mut last_eval_seq,
        mut last_eval_at,
        mut eval_dirty,
        mut last_scan_at,
        mut last_scan_seq,
        mut exit_status,
        mut interactive_qos,
        mut publish_pending,
        mut last_published,
        mut batch_filled,
        mut repaint,
        mut blank_since,
        mut replaying,
        mut live,
        mut output_stream_supported,
        mut live_run,
        mut live_from,
        mut drained,
        mut subscribe_eagerly,
        mut history_quiet,
        mut history_paged,
        mut park_for,
    } = *state;
    // Whether the last liveness probe could not tell, so its incident is
    // recorded once per run of failures rather than every tick.
    let mut liveness_unknown = false;
    // Declared after the watcher so it is dropped first: the doorbell is
    // cleared before the kqueue it rings closes. A park forgets it instead,
    // leaving the doorbell set on the kqueue the parked state keeps open.
    let wake_registration = PumpWakeRegistration(&shared.pump_wake);
    if resumed {
        // A new thread, at the default class until the loop raises it.
        set_current_thread_interactive(false);
        interactive_qos = false;
    }

    while !shared.stop.load(Ordering::SeqCst) && exit_status.is_none() {
        if shared.reset_requested.swap(false, Ordering::SeqCst) {
            // Between chunks every consumed byte has been fed, so the reset
            // and the checkpoint below describe the same point in the log.
            // The checkpoint is the durable replay boundary: a restart seeds
            // from it and replays only bytes written after this offset,
            // never the pre-reset output. Partial marker bytes travel with it.
            {
                let mut screen = shared.screen.lock().expect("screen");
                screen.reset();
                shared.keyboard_known.store(true, Ordering::SeqCst);
            }
            shared.reset_generation.fetch_add(1, Ordering::SeqCst);
            shared.bump_state_version();
            persist_checkpoint(
                &shared,
                &checkpoint_path,
                offset,
                &marker_buffer,
                &mut last_checkpoint_key,
            );
            checkpoint_dirty_at = None;
            shared.grid_wake.notify();
        }
        if shared.clear_requested.swap(false, Ordering::SeqCst) {
            // Same boundary as a reset: every consumed byte is fed, so the
            // checkpoint below keeps a restart from replaying the history
            // that was just cleared. A program that entered the alternate
            // screen since the request is left alone.
            let cleared = shared.screen.lock().expect("screen").clear_scrollback();
            if cleared {
                shared.bump_state_version();
                persist_checkpoint(
                    &shared,
                    &checkpoint_path,
                    offset,
                    &marker_buffer,
                    &mut last_checkpoint_key,
                );
                checkpoint_dirty_at = None;
                shared.grid_wake.notify();
            }
        }
        scan_artifacts_if_due(&shared, &mut last_scan_at, &mut last_scan_seq);
        // Subscribe from where this pump stands. A Holder that resumes sends
        // the bytes we have not read itself, so this works at any distance
        // behind it, and it is what bounds that distance: while we are
        // subscribed the Holder reads its PTY no faster than we take output,
        // so a flood cannot outrun us past what its log keeps.
        //
        // An older Holder only streams from its live offset. Subscribing to
        // one while still catching up is worse than none: it begins filling a
        // queue this loop is not yet reading, and once that queue is full it
        // waits on it for every chunk. For those, wait for a drained log,
        // which keeps the handover to a few frames.
        if output_stream_supported && live.is_none() && (drained || subscribe_eagerly) {
            match client.open_output_stream_from(offset) {
                // Starts at `offset`, or later only if the log has already
                // rotated past it, which the log read below records.
                Ok(Some(stream)) if stream.resumed() => {
                    live_from = stream.start_offset();
                    live = Some(stream);
                    subscribe_eagerly = true;
                }
                Ok(Some(stream)) => {
                    subscribe_eagerly = false;
                    // A drained log does not mean the holder is where the log
                    // ends: writes are queued, so it can be megabytes further on.
                    // Subscribing across that distance is the worst case — the
                    // holder fills a queue this loop cannot read until the file
                    // catches up, then drops it for being full, and both ends
                    // repeat. Take the subscription only when the gap is small
                    // enough to close immediately, and otherwise keep tailing and
                    // try again the next time the log runs dry.
                    live_from = stream.start_offset();
                    if live_from.saturating_sub(offset) <= LIVE_HANDOVER_GAP {
                        live = Some(stream);
                    }
                }
                Ok(None) => output_stream_supported = false,
                Err(_) => subscribe_eagerly = false,
            }
            drained = false;
        }
        // Frames only once the file has been followed up to where they begin.
        let streaming = live.is_some() && offset >= live_from;
        // Nothing is pending: the pump would sleep until a frame, a hangup or
        // the doorbell. Instead of sleeping on this thread, hand the state to
        // the reactor and let the thread go.
        let parks_here = streaming
            && repaint.is_none()
            && publish_pending.is_none()
            && park_next
            && watcher.is_some()
            && live.as_ref().and_then(park_descriptor).is_some();
        let woke = std::mem::take(&mut resumed) && parks_here;
        if parks_here
            && !woke
            && may_park
            && let (Some(parking), Some(descriptor)) =
                (watcher.as_mut(), live.as_ref().and_then(park_descriptor))
            && parking.arm_stream(descriptor)
        {
            std::mem::forget(wake_registration);
            return HeldTurn::Parked(Box::new(HeldPump {
                shared,
                engine,
                client,
                exit_marker_floor,
                manifest_id,
                checkpoint_path,
                replay_until,
                offset,
                watcher,
                marker_buffer,
                park_next,
                last_checkpoint_key,
                checkpoint_dirty_at,
                last_liveness,
                last_foreground_sample,
                last_activity,
                last_interaction_seen,
                last_eval_seq,
                last_eval_at,
                eval_dirty,
                last_scan_at,
                last_scan_seq,
                exit_status,
                interactive_qos,
                publish_pending,
                last_published,
                batch_filled,
                repaint,
                blank_since,
                replaying,
                live,
                output_stream_supported,
                live_run,
                live_from,
                drained,
                subscribe_eagerly,
                history_quiet,
                history_paged,
                park_for,
            }));
        }
        let from_log;
        let (start, chunk): (u64, &[u8]) = match live.as_mut().filter(|_| streaming) {
            Some(stream) => {
                // Once a redraw is pending, the next empty read is what
                // publishes it. Waiting the ordinary idle tick here held an
                // otherwise complete mouse-driven TUI frame for 100 ms. Keep
                // draining within the batch deadline, then publish even if
                // the child produces no more output. Truly idle sessions
                // retain their existing blocking wait.
                let timeout = match (repaint, publish_pending) {
                    (Some(RepaintHold::Erased(until)), _) => {
                        until.saturating_duration_since(Instant::now())
                    }
                    (Some(RepaintHold::Redrawing(until)), _) => until
                        .saturating_duration_since(Instant::now())
                        .min(OUTPUT_BATCH_CEILING),
                    (None, Some(started)) => {
                        held_batch_wait(started.elapsed(), last_published.map(|at| at.elapsed()))
                    }
                    (None, None) => match (park_next, watcher.as_mut(), park_descriptor(stream)) {
                        // Nothing is pending: sleep until a frame, a hangup or
                        // the doorbell, then take whatever is there at once.
                        (true, Some(watcher), Some(descriptor)) => {
                            // Woken from the reactor: the events are already
                            // waiting, so collect them without sleeping.
                            let replaced = if woke {
                                watcher.drain_events()
                            } else {
                                watcher.park(descriptor, park_for)
                            };
                            if replaced {
                                shared.log.lock().expect("log").invalidate_read_handle();
                            }
                            Duration::ZERO
                        }
                        _ => shared.quiet_tick(),
                    },
                };
                match stream.next_run_into(timeout, LOG_READ_BUDGET, &mut live_run) {
                    // Contiguous by construction, and checked anyway: a run
                    // that does not start where the last one ended means
                    // something raced, and the log is the authority to fall
                    // back on rather than feed the emulator a gap it cannot
                    // detect.
                    Ok(Some(at)) if at == offset => (offset, &live_run[..]),
                    Ok(Some(_)) => {
                        live = None;
                        continue;
                    }
                    // Quiet: fall through to the timers with nothing to feed.
                    Ok(None) => (offset, &[][..]),
                    Err(_) => {
                        // Dropped for falling behind, or the child is gone.
                        // The log has every byte; resume from it. The open
                        // socket was standing in for the liveness probe, so
                        // the next quiet pass probes rather than waiting out
                        // an interval.
                        live = None;
                        last_liveness = Instant::now()
                            .checked_sub(LIVENESS_INTERVAL)
                            .unwrap_or(last_liveness);
                        continue;
                    }
                }
            }
            None => {
                let mut log = shared.log.lock().expect("log");
                log.refresh_from_disk();
                from_log = log.read(offset, LOG_READ_BUDGET);
                (from_log.0, &from_log.1[..])
            }
        };
        // A full read means the tail is not caught up, so this pass may hold
        // half a repaint. Publishing it would flicker; fold the rest into the
        // same frame instead — bounded, so a holder streaming faster than we
        // parse still updates.
        // "Nothing more is waiting." A short log read means the file is
        // drained; a live frame says nothing either way, since the holder may
        // already have more, so only an empty poll settles the stream.
        let caught_up = if streaming {
            chunk.is_empty()
        } else {
            chunk.len() < LOG_READ_BUDGET
        };

        // Quiet mid-erase is not the end of a frame: the redraw is still on its
        // way, so wait for it rather than publish the erased screen.
        let awaiting_redraw = chunk.is_empty()
            && matches!(repaint, Some(RepaintHold::Erased(until)) if Instant::now() < until);
        if chunk.is_empty() && !awaiting_redraw {
            batch_filled = None;
            repaint = None;
            blank_since = None;
            shared.awaiting_redraw.store(false, Ordering::SeqCst);
            if publish_pending.take().is_some() {
                last_published = Some(Instant::now());
                shared.grid_wake.notify();
            }
        }
        if chunk.is_empty() {
            // Output stopped with a screen detection has not judged yet: this
            // is the settle, and it is what makes throttling safe. A screen
            // still waiting for its redraw is not settled.
            if eval_dirty && !awaiting_redraw {
                eval_dirty = false;
                last_eval_at = Some(Instant::now());
                let observation = {
                    let mut screen = shared.screen.lock().expect("screen");
                    evaluate_if_screen_changed(
                        &shared,
                        &mut screen,
                        &engine,
                        &manifest_id,
                        &mut last_eval_seq,
                    )
                };
                let mut reducer = shared.reducer.lock().expect("reducer");
                reduce_program_status(&shared, &mut reducer, SystemTime::now());
                if let Some(observation) = observation {
                    let outcome =
                        reducer.reduce(StatusSignal::Screen(observation), SystemTime::now());
                    apply(&shared, &outcome);
                }
            }
            release_stalled_sync(&shared);
            if live.is_none() && !replaying {
                drained = true;
            }
            if replaying {
                replaying = false;
                // The replay tail is drained: checkpoint immediately, as the
                // Swift daemon does right after `replayExistingLog`.
                shared.screen.lock().expect("screen").release_idle_memory();
                if checkpoint_dirty_at.take().is_some() {
                    persist_checkpoint(
                        &shared,
                        &checkpoint_path,
                        offset,
                        &marker_buffer,
                        &mut last_checkpoint_key,
                    );
                }
            } else if checkpoint_dirty_at.is_some_and(|(first, last)| {
                last.elapsed() >= CHECKPOINT_SETTLE || first.elapsed() >= CHECKPOINT_MAX_STALENESS
            }) {
                checkpoint_dirty_at = None;
                // Output has been quiet for a second (or keeps streaming past
                // the staleness bound, when the rows are reused at once).
                shared.screen.lock().expect("screen").release_idle_memory();
                // The export reads paged-out history back a block at a time:
                // one open of the swap file for all of them.
                let _reading = shared.history_reading();
                persist_checkpoint(
                    &shared,
                    &checkpoint_path,
                    offset,
                    &marker_buffer,
                    &mut last_checkpoint_key,
                );
            }
            let should_be_interactive = shared.was_recently_touched();
            if should_be_interactive != interactive_qos {
                set_current_thread_interactive(should_be_interactive);
                interactive_qos = should_be_interactive;
            }
            // Quiet: block on the log watcher, which wakes the instant the
            // holder appends — the tick interval is only the ceiling for
            // reducer timers and the liveness probe. Attached or Working
            // sessions keep the fast ceiling; idle background ones stretch it.
            let log_replaced = match watcher.as_mut() {
                // A subscription already waited a tick for its frame; waiting
                // again here would add one to every quiet pass.
                _ if streaming => false,
                Some(watcher) => watcher.wait(match repaint {
                    Some(hold) => hold.until().saturating_duration_since(Instant::now()),
                    None => shared.quiet_tick(),
                }),
                None => {
                    std::thread::sleep(shared.quiet_tick());
                    false
                }
            };
            if log_replaced {
                // The watcher's descriptor followed the retired inode through
                // rotation. Make the cached payload reader reopen the path as
                // well, matching the Swift daemon's logDidChange(rearm:).
                shared.log.lock().expect("log").invalidate_read_handle();
            }
            let outcome = shared
                .reducer
                .lock()
                .expect("reducer")
                .reduce(StatusSignal::Tick, SystemTime::now());
            apply(&shared, &outcome);
            expire_stale_progress(&shared);
            let interaction = shared.last_interaction.load(Ordering::Relaxed);
            if interaction != last_interaction_seen {
                last_interaction_seen = interaction;
                last_activity = Some(Instant::now());
            }
            if held_foreground_sample_due(
                last_activity.map(|at| at.elapsed()),
                last_foreground_sample.map(|at| at.elapsed()),
            ) {
                last_foreground_sample = Some(Instant::now());
                if sample_held_pty_facts(&shared, &client, &manifest_id) == Some(true) {
                    last_liveness = Instant::now();
                }
            }

            let liveness_interval = if streaming {
                STREAMING_LIVENESS_INTERVAL
            } else {
                LIVENESS_INTERVAL
            };
            if last_liveness.elapsed() >= liveness_interval {
                last_liveness = Instant::now();
                let liveness = client.liveness();
                match liveness {
                    HolderLiveness::Unknown(kind) if !liveness_unknown => {
                        diri_telemetry::incident!(
                            "session.holder_liveness_unknown",
                            session = diri_telemetry::id(&shared.id),
                            io = diri_telemetry::io_error(&std::io::Error::from(kind)),
                        );
                    }
                    _ => {}
                }
                liveness_unknown = matches!(liveness, HolderLiveness::Unknown(_));
                if pump_holder_gone(liveness, &shared) {
                    // One last look for a marker that raced the probe.
                    let (_, tail) = {
                        let mut log = shared.log.lock().expect("log");
                        log.refresh_from_disk();
                        log.read(offset, 64 << 10)
                    };
                    if tail.is_empty() {
                        // Markerless death: the child is gone but how is
                        // unknowable.
                        break;
                    }
                }
            }
            // Park only on the subscription: its hangup is the liveness
            // signal, and a log-only pump keeps probing on its tick.
            let parking = streaming
                && repaint.is_none()
                && publish_pending.is_none()
                && !eval_dirty
                && !replaying
                && checkpoint_dirty_at.is_none()
                && last_activity.is_none_or(|at| at.elapsed() > FOREGROUND_SETTLE)
                && !idle_work_pending(&shared, &manifest_id, last_scan_at, last_scan_seq);
            park_for = IDLE_PARK;
            if parking {
                // Give back what output, a checkpoint or an artifact scan left
                // decoded or allocated before sleeping. Cheap when there is
                // nothing to give back, and parks are rare.
                shared.screen.lock().expect("screen").compact_idle();
                let expedite = shared.page_out_requested.swap(false, Ordering::AcqRel);
                if !history_paged {
                    park_for = page_out_idle_history(
                        &shared,
                        &checkpoint_path,
                        &mut history_quiet,
                        &mut history_paged,
                        expedite,
                    )
                    .min(IDLE_PARK);
                }
                #[cfg(target_os = "macos")]
                if expedite {
                    unsafe extern "C" {
                        fn malloc_zone_pressure_relief(
                            zone: *mut std::ffi::c_void,
                            goal: usize,
                        ) -> usize;
                    }
                    // SAFETY: a null zone and zero goal release unused pages from all zones.
                    unsafe { malloc_zone_pressure_relief(std::ptr::null_mut(), 0) };
                }
                if !park_next {
                    // Output just went quiet: its buffers are not needed
                    // until the next burst, which reallocates them.
                    live_run = Vec::new();
                    if let Some(stream) = live.as_mut() {
                        stream.release_idle_buffer();
                    }
                }
            }
            park_next = parking;
            continue;
        }
        park_next = false;
        // New output: history is live again, and the page-out clock restarts
        // at the next park.
        history_quiet = None;
        history_paged = false;

        trace_hop!(OutputReceived);
        // A rotation can move the readable floor past us; resynchronize.
        if start > offset {
            HELD_OUTPUT_SKIPPED.fetch_add(start - offset, Ordering::Relaxed);
            diri_telemetry::warn_event!(
                "session.held_output_skipped",
                session = diri_telemetry::id(&shared.id),
                bytes = start - offset,
            );
            marker_buffer.clear();
        }
        offset = start + chunk.len() as u64;
        shared.held_screen_offset.store(offset, Ordering::SeqCst);
        last_liveness = Instant::now();

        // The floor is an incarnation boundary, so no marker straddles it:
        // markers wholly below are stripped but their statuses ignored.
        let honored_from = exit_marker_floor
            .saturating_sub(start)
            .min(chunk.len() as u64) as usize;
        // Ordinary output carries no exit marker, and accumulating it only to
        // be handed the same bytes back costs several copies of everything a
        // session ever prints. When there is nothing buffered and nothing
        // marker-shaped in the chunk, it is fed where it lies.
        let staged;
        let output: &[u8] = if honored_from == 0
            && marker_buffer.is_empty()
            && HolderExitMarker::absent_from(chunk)
        {
            chunk
        } else {
            let mut assembled = Vec::new();
            if honored_from > 0 {
                marker_buffer.extend_from_slice(&chunk[..honored_from]);
                let (replayed, _stale_exit) = HolderExitMarker::drain(&mut marker_buffer);
                assembled.extend_from_slice(&replayed);
                if start + honored_from as u64 >= exit_marker_floor {
                    marker_buffer.clear(); // an unfinished stale marker ends here
                }
            }
            if honored_from < chunk.len() {
                marker_buffer.extend_from_slice(&chunk[honored_from..]);
                let (live, exit) = HolderExitMarker::drain(&mut marker_buffer);
                assembled.extend_from_slice(&live);
                if exit.is_some() {
                    exit_status = exit;
                }
            }
            staged = assembled;
            &staged
        };

        if !output.is_empty() {
            let now = Instant::now();
            checkpoint_dirty_at = Some((checkpoint_dirty_at.map_or(now, |(first, _)| first), now));
            // Detection snapshots the whole screen and walks it with the
            // manifest's patterns. That is cheap per screen and ruinous per
            // read: a session streaming output produces thousands of reads a
            // second, and paying for it on each one puts the pump behind the
            // holder — which shows up as latency, because a query the child
            // makes cannot be answered until the pump reaches it. While output
            // is still backed up it runs on a timer, and the moment the pump
            // catches up it runs again, so a settled screen is never stale.
            let evaluate_now = last_eval_at.is_none_or(|at: Instant| at.elapsed() >= EVAL_INTERVAL);
            eval_dirty = !evaluate_now;
            let (observation, replies, filled_after, cols, complete, line_edit) = {
                let mut screen = shared.screen.lock().expect("screen");
                let historical_bytes =
                    replay_until.saturating_sub(start).min(output.len() as u64) as usize;
                if batch_filled.is_none() {
                    batch_filled = Some(screen.filled_cells());
                    screen.mark_row_baseline();
                }
                let synchronized = screen.synchronized_updates_completed();
                screen.feed_with_history(output, historical_bytes);
                shared
                    .held_parsed_bytes
                    .fetch_add(output.len() as u64, Ordering::Relaxed);
                let complete = screen.synchronized_updates_completed() != synchronized
                    && !screen.in_synchronized_update();
                let lost = batch_filled.is_some_and(|before| screen.filled_cells() < before);
                // Only asked once cells are gone, so output that adds pays
                // nothing for it.
                let line_edit = lost && screen.lost_cells_only_on_cursor_row();
                // Raised before the lock drops, so no publisher reads the
                // erase in between; see `repaint_hold` for when it lowers.
                if !replaying
                    && offset > replay_until
                    && !complete
                    && !line_edit
                    && (blank_since.is_some() || lost)
                {
                    shared.awaiting_redraw.store(true, Ordering::SeqCst);
                }
                if screen.has_notifications() {
                    shared.bump_state_version();
                }
                if screen.take_bell() {
                    shared.bell.store(true, Ordering::Release);
                    shared.wake_state_watcher();
                }
                if let Some(status) = screen.take_agent_exit() {
                    note_agent_exit(&shared, status, &mut screen);
                }
                let replies = screen.take_replies();
                let observation = if evaluate_now {
                    last_eval_at = Some(Instant::now());
                    evaluate_if_screen_changed(
                        &shared,
                        &mut screen,
                        &engine,
                        &manifest_id,
                        &mut last_eval_seq,
                    )
                } else {
                    None
                };
                (
                    observation,
                    replies,
                    screen.filled_cells(),
                    screen.size().0,
                    complete,
                    line_edit,
                )
            };
            // The child is blocked reading the answer to its query, so send it
            // through the holder's input path before publishing anything.
            //
            // Not for replayed history: those queries were asked by a program
            // that has already moved on — often one that has exited — and the
            // answers would arrive as unsolicited keystrokes. They are taken
            // and dropped so a replayed query cannot leak into the live
            // stream.
            //
            // The boundary is the log tail at attach, not whether the tail has
            // been drained: a child that asks the moment it starts — which a
            // shell setting up its prompt does — would otherwise be answered
            // only if the pump happened to see an empty read first.
            let historical = offset <= replay_until;
            if !replies.is_empty() && !historical {
                let _ = client.write(&replies);
            }
            if !historical && !replaying {
                shared.grid_wake.note_output_for_telemetry();
            }
            let batch_started = *publish_pending.get_or_insert_with(Instant::now);
            if !historical && !replaying {
                repaint = batch_filled.and_then(|filled_before| {
                    repaint_hold(
                        &mut blank_since,
                        batch_started,
                        filled_before,
                        filled_after,
                        complete,
                        line_edit,
                        Instant::now(),
                    )
                });
            }
            // A keystroke's echo cannot wait for the empty poll that proves
            // the burst is over; see [`EchoRequest`].
            let answers_input = !historical
                && !replaying
                && batch_filled.is_some_and(|filled_before| {
                    let now = Instant::now();
                    shared.take_echo_if(|request| {
                        request.answered_by(
                            now,
                            filled_before,
                            filled_after,
                            cols,
                            complete,
                            line_edit,
                        )
                    })
                });
            shared
                .awaiting_redraw
                .store(repaint.is_some(), Ordering::SeqCst);
            let settled = match repaint {
                Some(RepaintHold::Erased(until)) => Instant::now() >= until,
                Some(RepaintHold::Redrawing(until)) => caught_up || Instant::now() >= until,
                None => caught_up || batch_started.elapsed() >= OUTPUT_BATCH_CEILING,
            };
            if settled || answers_input {
                publish_pending = None;
                batch_filled = None;
                repaint = None;
                blank_since = None;
                last_published = Some(Instant::now());
                shared.awaiting_redraw.store(false, Ordering::SeqCst);
                shared.grid_wake.notify();
            }
            let now = SystemTime::now();
            let mut reducer = shared.reducer.lock().expect("reducer");
            if !replaying {
                let outcome = reducer.reduce(StatusSignal::PtyOutputActivity, now);
                apply(&shared, &outcome);
            }
            reduce_program_status(&shared, &mut reducer, now);
            if let Some(observation) = observation {
                let outcome = reducer.reduce(StatusSignal::Screen(observation), now);
                apply(&shared, &outcome);
            }
            drop(reducer);
            if !replaying {
                last_activity = Some(Instant::now());
                if held_busy_sample_due(last_foreground_sample.map(|at| at.elapsed())) {
                    last_foreground_sample = Some(Instant::now());
                    sample_held_pty_facts(&shared, &client, &manifest_id);
                }
            }
        }
    }

    if interactive_qos {
        set_current_thread_interactive(false);
    }

    // A repaint still being assembled when the holder exited is the last thing
    // clients will ever see of this session: publish it.
    shared.awaiting_redraw.store(false, Ordering::SeqCst);
    if publish_pending.take().is_some() {
        shared.grid_wake.notify();
    }

    // Detaching or exiting: capture the final screen, so the next daemon
    // seeds from a checkpoint instead of pushing a raw tail through a fresh
    // emulator — the Swift daemon's teardown persist.
    if checkpoint_dirty_at.is_some() {
        persist_checkpoint(
            &shared,
            &checkpoint_path,
            offset,
            &marker_buffer,
            &mut last_checkpoint_key,
        );
    }

    if shared.stop.load(Ordering::SeqCst) && exit_status.is_none() {
        return HeldTurn::Done; // detaching, not exiting: the held child lives on
    }

    let exit = exit_status.map(|status| match (status.code, status.signal) {
        (_, Some(signal)) => Exit::Signal(signal),
        (code, None) => Exit::Code(code.unwrap_or(-1)),
    });
    *shared.exit.lock().expect("exit") = exit;
    let interrupted = interrupted_exit(&shared, exit);
    // The marker is the last thing the Holder writes after draining the PTY,
    // so reaching it with nothing buffered means the retained screen is the
    // whole run. A partial marker means the drain is not proven; retain
    // nothing rather than something that may be missing its tail.
    if let Some(exit) = exit
        && marker_buffer.is_empty()
    {
        let (_, checkpoint) = capture_checkpoint(&shared, offset, &marker_buffer);
        let exit = match exit {
            Exit::Code(code) => diri_proto::ExitInfo {
                reason: diri_proto::ExitReason::Exited,
                code: Some(code),
                signal: None,
                system_restart: false,
                interrupted,
            },
            Exit::Signal(signal) => diri_proto::ExitInfo {
                reason: diri_proto::ExitReason::Signaled,
                code: None,
                signal: Some(signal),
                system_restart: false,
                interrupted,
            },
        };
        *shared.completed.lock().expect("completed capture") =
            Some(CompletedCapture { checkpoint, exit });
    }
    conclude_exit(&shared, exit, exit_facts(exit), interrupted);
    record_exit_telemetry(&shared);
    HeldTurn::Done
}

/// Whether an exit Diri did not ask for came from outside the Agent: its
/// Holder vanished without reporting one, or a termination signal killed it
/// (directly, or caught and turned into the shell's `128 + signal` code).
/// macOS ends a whole process coalition this way when an app an Agent
/// launched is force-quit, and under memory pressure; neither is the Agent
/// finishing, so the session is offered back like a restart-ended one.
fn interrupted_exit(shared: &Shared, exit: Option<Exit>) -> bool {
    !shared.terminate_requested.load(Ordering::SeqCst) && is_outside_kill(exit)
}

fn is_outside_kill(exit: Option<Exit>) -> bool {
    use diri_platform::signals::{SIGHUP, SIGKILL, SIGTERM};
    const KILLS: [i32; 3] = [SIGHUP, SIGKILL, SIGTERM];
    match exit {
        None => true,
        Some(Exit::Signal(signal)) => KILLS.contains(&signal),
        Some(Exit::Code(code)) => KILLS.iter().any(|signal| code == 128 + signal),
    }
}

#[cfg(all(test, unix))]
mod outside_kill_tests {
    use super::{Exit, is_outside_kill};

    #[test]
    fn only_a_vanished_holder_or_a_termination_kill_counts() {
        // The 2026-10-04 force-quit: Holders gone without a marker, and Agents
        // SIGTERMed by macOS (some caught it and exited 143).
        assert!(is_outside_kill(None));
        assert!(is_outside_kill(Some(Exit::Signal(libc::SIGTERM))));
        assert!(is_outside_kill(Some(Exit::Signal(libc::SIGKILL))));
        assert!(is_outside_kill(Some(Exit::Signal(libc::SIGHUP))));
        assert!(is_outside_kill(Some(Exit::Code(143))));
        assert!(is_outside_kill(Some(Exit::Code(137))));
        // The Agent's own ending, or the person's Ctrl-C, stays a plain exit.
        assert!(!is_outside_kill(Some(Exit::Code(0))));
        assert!(!is_outside_kill(Some(Exit::Code(1))));
        assert!(!is_outside_kill(Some(Exit::Code(130))));
        assert!(!is_outside_kill(Some(Exit::Signal(libc::SIGINT))));
        assert!(!is_outside_kill(Some(Exit::Signal(libc::SIGSEGV))));
    }
}

/// The held-output follower is on the input-to-pixel path while a terminal is
/// attached, but the same thread may later follow background work. Raise its
/// Apple QoS only for the existing hot window and restore the default class
/// when it cools; other platforms keep their native scheduler behavior.
#[cfg(target_vendor = "apple")]
fn set_current_thread_interactive(interactive: bool) {
    let qos = if interactive {
        libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE
    } else {
        libc::qos_class_t::QOS_CLASS_DEFAULT
    };
    // SAFETY: this changes only the calling thread's QoS class. Priority zero
    // is the documented relative priority for both selected classes.
    let _ = unsafe { libc::pthread_set_qos_class_self_np(qos, 0) };
}

#[cfg(not(target_vendor = "apple"))]
fn set_current_thread_interactive(_interactive: bool) {}

/// The modes the screen still has on, from the same emulator that reduces
/// status (a remote session's raw output feeds it too).
fn terminal_modes_left(shared: &Shared) -> crate::telemetry::LeftModes {
    crate::telemetry::LeftModes::of(&shared.screen.lock().expect("screen"))
}

/// Records how the child ended, once: `session.exit`, plus an incident when a
/// launch this Engine made died on its own within [`EARLY_EXIT`].
///
/// [`EARLY_EXIT`]: crate::telemetry::EARLY_EXIT
fn record_exit_telemetry(shared: &Shared) {
    if !diri_telemetry::is_enabled() || shared.exit_recorded.swap(true, Ordering::SeqCst) {
        return;
    }
    let exit = *shared.exit.lock().expect("exit");
    let (code, signal) = match exit {
        Some(Exit::Code(code)) => (Some(code), None),
        Some(Exit::Signal(signal)) => (None, Some(signal)),
        None => (None, None),
    };
    let requested = shared.terminate_requested.load(Ordering::SeqCst);
    let runtime = shared.launched_at.map(|launched| launched.elapsed());
    let left = terminal_modes_left(shared);
    diri_telemetry::event!(
        "session.exit",
        session = diri_telemetry::id(&shared.id),
        agent = diri_telemetry::id(&shared.agent),
        code = code,
        signal = signal,
        requested = requested,
        runtime_s = runtime.map(|runtime| runtime.as_secs()),
        adopted = runtime.is_none(),
        modes = left.any().then(|| left.fields()),
    );
    if requested {
        return;
    }
    let failed = exit.is_none() || code.is_some_and(|code| code != 0) || signal.is_some();
    if failed && runtime.is_some_and(|runtime| runtime < crate::telemetry::EARLY_EXIT) {
        diri_telemetry::incident!(
            "session.early_exit",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            kind = "exit",
            code = code,
            signal = signal,
            ms = runtime,
        );
    }
    if left.corrupts_input() {
        diri_telemetry::warn_event!(
            "session.modes_left_on_exit",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            kind = "pty_exit",
            modes = left.fields(),
        );
    }
}

/// Whether the agent a `returnToLoginShell` wrapper started has already gone,
/// leaving its login shell in the foreground. `None` when the Holder cannot
/// say.
fn agent_returned_to_shell(client: &HolderClient) -> Option<bool> {
    let stat = client.stat().ok()?;
    Some(shell_is_back(
        stat.alive,
        stat.foreground_pid,
        stat.child_pid,
        || crate::holder::process_tree::has_children(stat.child_pid),
    ))
}

/// The wrapper is `<shell> -c "agent; …; exec <shell>"`. Whether the agent
/// gets its own foreground job depends on the shell: `zsh -i -c` gives it
/// one, but `fish -c` (and `sh -c`) run it in the shell's own process group,
/// so the child's pid is the foreground group for the agent's whole life.
/// The group only rules the shell out; the agent is gone only once the
/// shell also has no child left running it.
fn shell_is_back(
    alive: bool,
    foreground_pgid: Option<i32>,
    child_pid: i32,
    shell_has_children: impl FnOnce() -> bool,
) -> bool {
    alive && foreground_pgid == Some(child_pid) && !shell_has_children()
}

/// Splits a shell's `$?` the way shells encode it: 128 + N is signal N.
fn split_shell_status(status: i32) -> (Option<i32>, Option<i32>) {
    match status {
        129..=192 => (None, Some(status - 128)),
        _ => (Some(status), None),
    }
}

/// The login-shell wrapper reported how its agent ended. Its exit status is
/// otherwise invisible: the PTY lives on as the shell, so `session.exit`
/// later carries the shell's status, not the agent's. The early-exit probe
/// reads the stored status to say why an agent died at startup.
///
/// The agent's `OSC 7501` records end with it; the pump hands the reducer
/// that change with the rest of this output.
fn note_agent_exit(shared: &Shared, status: i32, screen: &mut HeadlessScreen) {
    *shared.agent_exit.lock().expect("agent exit") = Some(status);
    shared.agent_ended.store(true, Ordering::SeqCst);
    shared.agent_exits.fetch_add(1, Ordering::SeqCst);
    shared.bump_state_version();
    if screen.end_program_status(diri_terminal_state::ProgramRemoval::ChildExited) {
        observe_program_status(shared, screen);
    }
    if status == 0
        && let Some(notice) = &shared.relaunch_notice
        && shows_relaunch_notice(screen, notice)
    {
        shared.relaunch_requested.store(true, Ordering::SeqCst);
        shared.bump_state_version();
        diri_telemetry::event!(
            "session.agent_relaunch_requested",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
        );
    }
    let (code, signal) = split_shell_status(status);
    let runtime = shared.launched_at.map(|launched| launched.elapsed());
    if status == 0 {
        diri_telemetry::event!(
            "session.agent_exited",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            source = "wrapper",
            code = code,
            runtime_s = runtime.map(|runtime| runtime.as_secs()),
        );
    } else {
        diri_telemetry::warn_event!(
            "session.agent_exited",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            source = "wrapper",
            code = code,
            signal = signal,
            runtime_s = runtime.map(|runtime| runtime.as_secs()),
        );
    }
}

/// Whether the agent's last words, the bottom lines above the wrapper's own
/// output, carry its relaunch notice. Only the bottom: an older notice still
/// higher up the screen (an earlier run's) must not restart a tab whose agent
/// the user has just quit. Rows are joined so a soft-wrapped notice matches.
fn shows_relaunch_notice(screen: &HeadlessScreen, notice: &str) -> bool {
    let lines = screen.lines();
    let bottom = lines
        .iter()
        .rev()
        .filter(|line| !line.trim().is_empty())
        .take(RELAUNCH_NOTICE_LINES)
        .collect::<Vec<_>>();
    bottom
        .iter()
        .rev()
        .map(|line| line.as_str())
        .collect::<String>()
        .contains(notice)
}

/// Non-blank bottom rows searched for a relaunch notice: the notice itself,
/// possibly wrapped, and the first prompt line of the shell that follows it.
const RELAUNCH_NOTICE_LINES: usize = 4;

fn record_returned_to_shell(shared: &Shared, early: bool, source: &'static str) {
    shared.agent_exits.fetch_add(1, Ordering::SeqCst);
    let left = terminal_modes_left(shared);
    let runtime = shared.launched_at.map(|launched| launched.elapsed());
    if early {
        let (code, signal) = shared
            .agent_exit
            .lock()
            .expect("agent exit")
            .map_or((None, None), split_shell_status);
        diri_telemetry::incident!(
            "session.early_exit",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            kind = "returned_to_shell",
            code = code,
            signal = signal,
            ms = runtime,
            modes = left.fields(),
        );
    } else {
        diri_telemetry::event!(
            "session.agent_exited",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            source = source,
            runtime_s = runtime.map(|runtime| runtime.as_secs()),
            modes = left.fields(),
        );
    }
    if left.corrupts_input() {
        diri_telemetry::warn_event!(
            "session.modes_left_on_exit",
            session = diri_telemetry::id(&shared.id),
            agent = diri_telemetry::id(&shared.agent),
            kind = "returned_to_shell",
            modes = left.fields(),
        );
    }
}

/// One probe, [`EARLY_EXIT`] after a launch: an agent that is already back at
/// its login shell by then failed to start (a resume of a conversation that
/// was never written prints "No conversation found" and exits), even though
/// the session itself lives on as a shell.
///
/// [`EARLY_EXIT`]: crate::telemetry::EARLY_EXIT
fn watch_early_return_to_shell(shared: &Arc<Shared>, client: &HolderClient) {
    if !diri_telemetry::is_enabled() {
        return;
    }
    let shared = Arc::clone(shared);
    let client = client.clone();
    let _ = std::thread::Builder::new()
        .name("diri-early-exit-probe".into())
        .spawn(move || {
            std::thread::sleep(crate::telemetry::EARLY_EXIT);
            if shared.stop.load(Ordering::SeqCst) || shared.exited.load(Ordering::SeqCst) {
                return;
            }
            if agent_returned_to_shell(&client) == Some(true) {
                record_returned_to_shell(&shared, true, "launch_probe");
            }
        });
}

/// Records a deferred launch that never produced a child: the session
/// reports exit 127, the spawn-failure convention the app already knows.
/// Input typed before a deferred exec was acknowledged to its writer, then
/// never (fully) reached the child. The writer has long returned, so this is
/// the session's record of it: which stage lost it and how much did arrive.
/// Only sizes are recorded, never the bytes, which may be a secret.
fn report_lost_launch_input(shared: &Shared, stage: &'static str, queued: &[u8], delivered: u64) {
    if queued.is_empty() {
        return;
    }
    diri_telemetry::incident!(
        "session.launch_input_lost",
        session = diri_telemetry::id(&shared.id),
        agent = diri_telemetry::id(&shared.agent),
        stage = stage,
        queued_bytes = queued.len(),
        delivered_bytes = delivered,
    );
    shared.lost_launch_input.store(
        queued.len() as u64 - delivered.min(queued.len() as u64),
        Ordering::SeqCst,
    );
}

fn mark_launch_failed(shared: &Shared, stage: &'static str, error: &crate::holder::HolderError) {
    diri_telemetry::incident!(
        "session.launch_failed",
        session = diri_telemetry::id(&shared.id),
        agent = diri_telemetry::id(&shared.agent),
        stage = stage,
        kind = crate::telemetry::holder_error_kind(error),
    );
    // Already reported as a launch failure, not as an early exit.
    shared.exit_recorded.store(true, Ordering::SeqCst);
    let exit = Some(Exit::Code(127));
    conclude_exit(shared, exit, exit_facts(exit), false);
}

/// How a child's exit reads to the reducer.
fn exit_facts(exit: Option<Exit>) -> (Option<i32>, Option<i32>) {
    match exit {
        Some(Exit::Code(code)) => (Some(code), None),
        Some(Exit::Signal(signal)) => (None, Some(signal)),
        None => (None, None),
    }
}

/// The one exit transition, in the order observers rely on: the exit facts,
/// the reducer's absorbing Exited status and its projection, and only then
/// the `exited` flag that `terminate` and the pumps poll.
fn conclude_exit(
    shared: &Shared,
    exit: Option<Exit>,
    (code, signal): (Option<i32>, Option<i32>),
    interrupted: bool,
) {
    *shared.exit.lock().expect("exit") = exit;
    let outcome = shared.reducer.lock().expect("reducer").reduce(
        StatusSignal::ProcessExit {
            code,
            signal,
            interrupted,
        },
        SystemTime::now(),
    );
    apply(shared, &outcome);
    shared.exited.store(true, Ordering::SeqCst);
}

/// Everything a checkpoint's content is a function of, mirroring the Swift
/// `CheckpointKey`: grid and cursor state derive from fed log bytes (tracked
/// by the offset and the screen's `content_seq`), so equal keys mean a
/// byte-identical checkpoint that need not be rewritten.
#[derive(Clone, PartialEq)]
struct CheckpointKey {
    keyboard_snapshot: Option<diri_terminal_state::KeyboardSnapshot>,
    keyboard: Option<diri_proto::terminal_input::KeyboardState>,
    offset: u64,
    content_seq: u64,
    marker_bytes: usize,
    alt_screen: bool,
    bracketed_paste: bool,
    mouse: MouseModes,
}

/// The final terminal of a held child that genuinely exited, with the exit
/// facts the same marker carried. Built only after the log was drained to it.
pub(crate) struct CompletedCapture {
    pub checkpoint: crate::checkpoint::ScreenCheckpoint,
    pub exit: diri_proto::ExitInfo,
}

/// Writes the current screen as a durable checkpoint, skipping the write when
/// nothing observable changed since the last one.
fn persist_checkpoint(
    shared: &Shared,
    path: &Path,
    offset: u64,
    marker_buffer: &[u8],
    last_key: &mut Option<CheckpointKey>,
) {
    let (key, checkpoint, history) = capture_checkpoint_with(shared, offset, marker_buffer, true);
    if last_key.as_ref() == Some(&key) {
        return;
    }
    let (rows, payload) = history.unwrap_or_default();
    // A failed write must not stop the session; the checkpoint is a cache.
    if checkpoint.write_with_history(path, rows, payload).is_ok() {
        *last_key = Some(key);
    }
}

/// Samples the emulator into a checkpoint and the key that identifies it.
fn capture_checkpoint(
    shared: &Shared,
    offset: u64,
    marker_buffer: &[u8],
) -> (CheckpointKey, crate::checkpoint::ScreenCheckpoint) {
    let (key, checkpoint, _) = capture_checkpoint_with(shared, offset, marker_buffer, false);
    (key, checkpoint)
}

/// With `encode_history`, history is returned encoded (row count, payload)
/// and the checkpoint's `history` is empty: rows are encoded as they are
/// read, so a full-history checkpoint never holds a cell copy of every row.
fn capture_checkpoint_with(
    shared: &Shared,
    offset: u64,
    marker_buffer: &[u8],
    encode_history: bool,
) -> (
    CheckpointKey,
    crate::checkpoint::ScreenCheckpoint,
    Option<(usize, Vec<u8>)>,
) {
    let (
        (history, encoded),
        history_metadata,
        grid,
        alt_screen,
        bracketed_paste,
        mouse,
        content_seq,
        keyboard,
        keyboard_snapshot,
    ) = {
        let mut screen = shared.screen.lock().expect("screen");
        let (history, encoded) = if encode_history {
            (Vec::new(), Some(screen.history_payload()))
        } else {
            (screen.history_snapshot(), None)
        };
        (
            (history, encoded),
            screen.history_metadata(),
            screen.full_snapshot(),
            screen.is_alt_screen(),
            screen.bracketed_paste(),
            screen.mouse_modes(),
            screen.content_seq(),
            shared
                .keyboard_known
                .load(Ordering::SeqCst)
                .then(|| screen.input_keyboard_state())
                .flatten(),
            shared
                .keyboard_known
                .load(Ordering::SeqCst)
                .then(|| screen.keyboard_snapshot())
                .flatten(),
        )
    };
    let key = CheckpointKey {
        keyboard_snapshot: keyboard_snapshot.clone(),
        keyboard,
        offset,
        content_seq,
        marker_bytes: marker_buffer.len(),
        alt_screen,
        bracketed_paste,
        mouse,
    };
    let checkpoint = crate::checkpoint::ScreenCheckpoint {
        keyboard_snapshot,
        keyboard,
        log_offset: offset,
        history,
        history_metadata,
        grid,
        marker_buffer: marker_buffer.to_vec(),
        alt_screen,
        bracketed_paste,
        mouse,
    };
    (key, checkpoint, encoded)
}

/// Wakes the held pump the moment the holder appends to the log, instead of
/// sleep-polling between reads. The Swift daemon used a DispatchSource for
/// exactly this; without it every byte of held-session output arrives up to a
/// quiet-tick late, which reads as ~10fps scrolling in a TUI.
#[cfg(target_os = "macos")]
mod log_watch {
    use std::path::{Path, PathBuf};
    use std::time::Duration;

    /// The `EVFILT_USER` identifier [`PumpWake`] triggers.
    pub const WAKE_IDENT: usize = 0x6469_7269;

    pub struct LogWatcher {
        kq: i32,
        fd: i32,
        path: PathBuf,
    }

    impl LogWatcher {
        pub fn new(path: &Path) -> Option<Self> {
            // SAFETY: plain kqueue creation; failure is handled.
            let kq = unsafe { libc::kqueue() };
            if kq < 0 {
                return None;
            }
            let mut watcher = Self {
                kq,
                fd: -1,
                path: path.to_path_buf(),
            };
            // The pump's doorbell: [`PumpWake`] triggers it, so a parked pump
            // can be woken without a descriptor of its own.
            let wake = libc::kevent {
                ident: WAKE_IDENT,
                filter: libc::EVFILT_USER,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            };
            // SAFETY: registering one initialized event; no output requested.
            unsafe { libc::kevent(kq, &wake, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
            watcher.arm();
            Some(watcher)
        }

        /// The kqueue a [`PumpWake`] rings.
        pub fn wake_descriptor(&self) -> i32 {
            self.kq
        }

        fn arm(&mut self) {
            if self.fd >= 0 {
                // SAFETY: closing a descriptor this struct owns.
                unsafe { libc::close(self.fd) };
                self.fd = -1;
            }
            let Ok(cpath) = std::ffi::CString::new(self.path.as_os_str().as_encoded_bytes()) else {
                return;
            };
            // SAFETY: O_EVTONLY opens for watching without inhibiting unmount.
            let fd = unsafe { libc::open(cpath.as_ptr(), libc::O_EVTONLY) };
            if fd < 0 {
                return; // not created yet: wait() degrades to a plain sleep
            }
            self.fd = fd;
            let event = libc::kevent {
                ident: fd as usize,
                filter: libc::EVFILT_VNODE,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: libc::NOTE_WRITE
                    | libc::NOTE_EXTEND
                    | libc::NOTE_DELETE
                    | libc::NOTE_RENAME,
                data: 0,
                udata: std::ptr::null_mut(),
            };
            // SAFETY: registering one initialized event; no output requested.
            unsafe {
                libc::kevent(
                    self.kq,
                    &event,
                    1,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                )
            };
        }

        /// Blocks until the log changes or `timeout` passes. EV_CLEAR keeps
        /// writes that land between waits queued, so wakeups are never lost.
        /// Returns true when rotation replaced the watched file, so the
        /// caller can invalidate any other descriptors for the old inode.
        pub fn wait(&mut self, timeout: Duration) -> bool {
            if self.fd < 0 {
                self.arm();
                if self.fd < 0 {
                    std::thread::sleep(timeout);
                    return false;
                }
            }
            self.wait_events(None, timeout)
        }

        /// [`Self::wait`], also returning once `stream` is readable (a frame
        /// or its hangup) or the pump's [`PumpWake`] rings. This is how an
        /// idle pump sleeps: no timer short of `timeout`, which callers make
        /// a long backstop.
        pub fn park(&mut self, stream: i32, timeout: Duration) -> bool {
            if self.fd < 0 {
                self.arm();
            }
            self.wait_events(Some(stream), timeout)
        }

        /// Registers `stream` like [`Self::park`] does, without waiting: the
        /// kqueue itself then turns readable on any event a park would have
        /// woken for, so the shared reactor can wait on it instead.
        pub fn arm_stream(&mut self, stream: i32) -> bool {
            if self.fd < 0 {
                self.arm();
            }
            let readable = libc::kevent {
                ident: stream as usize,
                filter: libc::EVFILT_READ,
                flags: libc::EV_ADD | libc::EV_ONESHOT,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            };
            // SAFETY: one initialized change; no output requested.
            unsafe {
                libc::kevent(
                    self.kq,
                    &readable,
                    1,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                ) == 0
            }
        }

        /// Collects every event waiting on the kqueue without sleeping, as
        /// a park that returned would have. Returns true when rotation
        /// replaced the watched file.
        pub fn drain_events(&mut self) -> bool {
            let zero = libc::timespec {
                tv_sec: 0,
                tv_nsec: 0,
            };
            let mut replaced = false;
            loop {
                // SAFETY: zeroed out-events and a valid zero timeout.
                let mut out: [libc::kevent; 4] = unsafe { std::mem::zeroed() };
                let woke = unsafe {
                    libc::kevent(self.kq, std::ptr::null(), 0, out.as_mut_ptr(), 4, &zero)
                };
                if woke <= 0 {
                    break;
                }
                replaced |= out[..woke as usize].iter().any(|event| {
                    event.filter == libc::EVFILT_VNODE
                        && event.fflags & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0
                });
            }
            if replaced {
                self.arm();
            }
            replaced
        }

        fn wait_events(&mut self, stream: Option<i32>, timeout: Duration) -> bool {
            let spec = libc::timespec {
                tv_sec: timeout.as_secs() as libc::time_t,
                tv_nsec: libc::c_long::from(timeout.subsec_nanos()),
            };
            // One-shot, so a later wait without the stream is never woken by
            // it; closing the socket removes the registration too.
            let readable = stream.map(|fd| libc::kevent {
                ident: fd as usize,
                filter: libc::EVFILT_READ,
                flags: libc::EV_ADD | libc::EV_ONESHOT,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            });
            let (changes, count) = match &readable {
                Some(event) => (event as *const libc::kevent, 1),
                None => (std::ptr::null(), 0),
            };
            // SAFETY: zeroed kevent output slot, valid timeout, and at most
            // one initialized change that outlives the call.
            let mut out = unsafe { std::mem::zeroed::<libc::kevent>() };
            let woke = unsafe { libc::kevent(self.kq, changes, count, &mut out, 1, &spec) };
            if woke > 0
                && out.filter == libc::EVFILT_VNODE
                && out.fflags & (libc::NOTE_DELETE | libc::NOTE_RENAME) != 0
            {
                // Rotation replaced the file: track the new incarnation.
                self.arm();
                return true;
            }
            false
        }
    }

    impl Drop for LogWatcher {
        fn drop(&mut self) {
            if self.fd >= 0 {
                // SAFETY: descriptors this struct owns.
                unsafe { libc::close(self.fd) };
            }
            unsafe { libc::close(self.kq) };
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use crate::log::OutputLog;

        #[test]
        fn replacement_tells_the_log_reader_to_reopen() {
            let root = tempfile::tempdir().expect("temp dir");
            let mut writer = OutputLog::open(root.path(), "s", 1 << 20, 64, false).expect("writer");
            writer.append(&[b'a'; 32]).expect("initial append");
            let mut reader = OutputLog::reader(root.path(), "s").expect("reader");
            let mut watcher = LogWatcher::new(reader.path()).expect("watcher");

            writer.append(&[b'b'; 40]).expect("rotating append");
            writer.append(b"after").expect("post-rotation append");
            writer.flush().expect("flush");

            assert!(
                watcher.wait(Duration::from_secs(1)),
                "rename/delete notification identifies the replacement"
            );
            reader.invalidate_read_handle();
            assert!(reader.refresh_from_disk());
            assert_eq!(reader.tail_offset(), 77);
            let (_, data) = reader.read(72, 16);
            assert_eq!(data, b"after");
        }
    }
}

/// Platform gap, named: non-macOS builds sleep-poll at the tick interval.
/// Linux wants an inotify equivalent here.
#[cfg(not(target_os = "macos"))]
mod log_watch {
    use std::path::Path;
    use std::time::Duration;

    pub struct LogWatcher;

    impl LogWatcher {
        pub fn new(_path: &Path) -> Option<Self> {
            None
        }

        pub fn wait(&mut self, timeout: Duration) -> bool {
            std::thread::sleep(timeout);
            false
        }

        pub fn wake_descriptor(&self) -> i32 {
            -1
        }

        pub fn park(&mut self, _stream: i32, timeout: Duration) -> bool {
            self.wait(timeout)
        }

        pub fn arm_stream(&mut self, _stream: i32) -> bool {
            false
        }

        pub fn drain_events(&mut self) -> bool {
            false
        }
    }
}

/// Where a parked held pump waits: the shared reactor, on the pump's own
/// log-watch kqueue (readable once a frame, a hangup, the doorbell or a log
/// change is waiting), with [`IDLE_PARK`] as the backstop.
#[cfg(target_os = "macos")]
mod held_park {
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use super::{HeldPump, run_held};
    use crate::holder::reactor;

    type Slot = Arc<Mutex<Option<Box<HeldPump>>>>;

    pub(super) fn available() -> bool {
        reactor::shared().is_some()
    }

    /// Hands a parked pump to the reactor, or gives it back.
    pub(super) fn park(state: Box<HeldPump>) -> Result<(), Box<HeldPump>> {
        let (Some(reactor), Some(kq)) = (
            reactor::shared(),
            state
                .watcher
                .as_ref()
                .map(|watcher| watcher.wake_descriptor()),
        ) else {
            return Err(state);
        };
        // The slot keeps the state, and with it the kqueue, open while the
        // registration can fire, and hands it back if it cannot.
        let within = state.park_for;
        let slot: Slot = Arc::new(Mutex::new(Some(state)));
        let waiting = Arc::clone(&slot);
        match reactor.when_readable_within(kq, within, move || resume(waiting)) {
            Ok(_) => Ok(()),
            Err(_) => Err(slot
                .lock()
                .expect("parked pump")
                .take()
                .expect("an unregistered park keeps its state")),
        }
    }

    /// Runs on the reactor: carries the pump on on a thread of its own.
    fn resume(slot: Slot) {
        let name = match slot.lock().expect("parked pump").as_ref() {
            Some(state) => format!("diri-session-{}", state.shared.id),
            None => return,
        };
        let taken = Arc::clone(&slot);
        let spawned = std::thread::Builder::new().name(name).spawn(move || {
            if let Some(state) = taken.lock().expect("parked pump").take() {
                run_held(state, true);
            }
        });
        if spawned.is_ok() {
            return;
        }
        // No thread to be had: the kqueue is still readable, so a re-armed
        // park fires again at once. Pause so that is a retry, not a spin.
        std::thread::sleep(Duration::from_millis(10));
        let Some(state) = slot.lock().expect("parked pump").take() else {
            return;
        };
        if let Err(state) = park(state) {
            // Neither a thread nor the reactor: the pump is lost. Let joins
            // through rather than hang them.
            state.shared.held_pump.end();
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod held_park {
    use super::HeldPump;

    pub(super) fn available() -> bool {
        false
    }

    pub(super) fn park(state: Box<HeldPump>) -> Result<(), Box<HeldPump>> {
        Err(state)
    }
}

/// Convenience for tests and callers that just want the shipped rules.
pub fn load_engine(manifests: &Path) -> std::io::Result<(Arc<ManifestEngine>, Vec<String>)> {
    let (engine, failed) = ManifestEngine::load_dir(manifests)?;
    Ok((Arc::new(engine), failed))
}

/// The reducer authority for an agent, as its manifest declares it.
///
/// This used to special-case "claude-code" in code. It is data: each manifest
/// carries `agent.statusAuthority`, so a new agent gets the right behavior by
/// existing as a file.
pub fn authority_for(manifest_id: &str, engine: &ManifestEngine) -> Authority {
    engine
        .manifest(manifest_id)
        .and_then(|manifest| manifest.agent.as_ref())
        .map_or(Authority::ProcessOnly, |agent| agent.authority())
}

#[cfg(test)]
mod quiet_tick_tests {
    use super::*;

    #[test]
    fn only_an_idle_untouched_session_takes_the_stretched_tick() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "tick".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "generic".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let log = OutputLog::writer(temp.path(), &spec.id).unwrap();
        let shared = new_shared(&spec, log, &engine, true);
        let wakeups_per_minute = |tick: Duration| 60_000 / tick.as_millis();

        // Starting and Working run debounce timers: fast.
        assert_eq!(shared.quiet_tick(), TICK_INTERVAL);
        *shared.status.lock().unwrap() = SessionStatus::Working;
        assert_eq!(shared.quiet_tick(), TICK_INTERVAL);

        // Idle and never touched: what a background remote tab is, and what
        // the remote pump polled at the fast interval regardless.
        *shared.status.lock().unwrap() = SessionStatus::Idle;
        assert_eq!(shared.quiet_tick(), IDLE_TICK_INTERVAL);
        assert_eq!(wakeups_per_minute(TICK_INTERVAL), 600, "before");
        assert_eq!(wakeups_per_minute(shared.quiet_tick()), 60, "after");

        // Input or an attach makes it interactive again at once.
        shared.note_hot();
        assert_eq!(shared.quiet_tick(), TICK_INTERVAL);

        // A local streaming shell whose foreground and reducer are settled
        // can park on its input/output descriptors even during that window.
        assert!(
            shared
                .reducer
                .lock()
                .unwrap()
                .seed(&SessionStatus::Idle, None)
        );
        shared.foreground_job.store(1, Ordering::SeqCst);
        assert!(!idle_work_pending(&shared, "shell", None, 0));
        shared.foreground_job.store(0, Ordering::SeqCst);
        assert!(idle_work_pending(&shared, "shell", None, 0));
    }
}

#[cfg(all(test, unix))]
mod holder_liveness_tests {
    use super::*;

    fn shared_with_child(pid: i32) -> (tempfile::TempDir, Arc<Shared>) {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "liveness".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "generic".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let log = OutputLog::writer(temp.path(), &spec.id).unwrap();
        let shared = new_shared(&spec, log, &engine, true);
        shared.child_pid.store(pid, Ordering::SeqCst);
        (temp, shared)
    }

    /// The 256-fd incident: a probe failing with EMFILE (or a refused or
    /// timed-out connect) over a running Agent must not end the session.
    #[test]
    fn an_unreachable_holder_over_a_live_agent_is_not_a_death() {
        let mut agent = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let (_temp, shared) = shared_with_child(agent.id() as i32);
        for kind in [
            std::io::ErrorKind::ConnectionRefused,
            std::io::ErrorKind::TimedOut,
            std::io::Error::from_raw_os_error(libc::EMFILE).kind(),
        ] {
            assert!(
                !pump_holder_gone(HolderLiveness::Unknown(kind), &shared),
                "{kind:?} is not evidence of death"
            );
        }
        assert!(!pump_holder_gone(HolderLiveness::Alive, &shared));
        assert!(pump_holder_gone(HolderLiveness::Dead, &shared));

        // A crashed Holder whose guard took the Agent with it: the stale
        // socket refuses, and the pid is gone too.
        agent.kill().unwrap();
        agent.wait().unwrap();
        assert!(pump_holder_gone(
            HolderLiveness::Unknown(std::io::ErrorKind::ConnectionRefused),
            &shared
        ));
    }

    #[test]
    fn an_unknown_probe_without_a_bound_pid_stays_alive() {
        let (_temp, shared) = shared_with_child(0);
        assert!(!pump_holder_gone(
            HolderLiveness::Unknown(std::io::ErrorKind::TimedOut),
            &shared
        ));
    }
}

#[cfg(test)]
mod held_batch_wait_tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn output_after_quiet_waits_only_the_quiet_window() {
        // Nothing published yet, or long enough ago: the batch publishes once
        // the stream has been silent for OUTPUT_QUIET (was the whole ceiling).
        assert_eq!(held_batch_wait(Duration::ZERO, None), OUTPUT_QUIET);
        assert_eq!(
            held_batch_wait(Duration::ZERO, Some(500 * MS)),
            OUTPUT_QUIET
        );
        assert_eq!(
            held_batch_wait(Duration::ZERO, Some(OUTPUT_BATCH_CEILING)),
            OUTPUT_QUIET
        );
    }

    #[test]
    fn continuous_output_stays_paced_by_the_ceiling() {
        // A batch that opened 1 ms after the last publication waits until the
        // cadence allows the next one, never sooner.
        assert_eq!(held_batch_wait(Duration::ZERO, Some(MS)), 7 * MS);
        assert_eq!(held_batch_wait(3 * MS, Some(4 * MS)), 4 * MS);
        // And never past its own ceiling.
        assert_eq!(held_batch_wait(7 * MS, Some(7 * MS)), MS);
        assert_eq!(held_batch_wait(OUTPUT_BATCH_CEILING, None), Duration::ZERO);
        assert_eq!(held_batch_wait(20 * MS, Some(MS)), Duration::ZERO);
    }

    #[test]
    fn the_quiet_window_is_shorter_than_a_display_frame() {
        assert!(OUTPUT_QUIET * 4 <= OUTPUT_BATCH_CEILING);
    }
}

#[cfg(test)]
mod held_foreground_tests {
    use super::*;

    #[test]
    fn a_quiet_shell_is_asked_for_its_foreground_group_on_a_slow_backstop() {
        // Ten minutes of 100 ms ticks while a silent job runs: the old pump
        // connected to the holder on every one of them.
        let tick = Duration::from_millis(100);
        let mut since_sample: Option<Duration> = None;
        let mut samples = 0;
        let ticks = 6_000;
        for _ in 0..ticks {
            since_sample = since_sample.map(|since| since + tick);
            if held_foreground_sample_due(None, since_sample) {
                samples += 1;
                since_sample = Some(Duration::ZERO);
            }
        }
        assert_eq!(samples, 300, "one per liveness interval, down from {ticks}");

        // Output or input keeps every tick sampling until the job the echoed
        // newline announced has had time to take the terminal.
        assert!(held_foreground_sample_due(
            Some(Duration::from_millis(900)),
            Some(tick)
        ));
        assert!(!held_foreground_sample_due(
            Some(Duration::from_millis(1100)),
            Some(tick)
        ));
        // Never sampled yet: ask.
        assert!(held_foreground_sample_due(None, None));
    }

    #[test]
    fn streaming_output_samples_holder_facts_at_a_bounded_rate() {
        // A draining shell delivers a frame every few hundred microseconds;
        // one second of it must cost ten Holder round trips, not thousands.
        let frame = Duration::from_micros(250);
        let mut since_sample: Option<Duration> = None;
        let mut samples = 0;
        for _ in 0..4_000 {
            since_sample = since_sample.map(|since| since + frame);
            if held_busy_sample_due(since_sample) {
                samples += 1;
                since_sample = Some(Duration::ZERO);
            }
        }
        assert_eq!(samples, 10);
        // The first frame of a burst is still sampled at once.
        assert!(held_busy_sample_due(None));
    }
}

#[cfg(test)]
mod resize_tests {
    #[cfg(unix)]
    use super::*;

    #[cfg(unix)]
    fn session(temp: &Path) -> Session {
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "resize".into(),
            pty: PtySpec::new(
                vec!["/bin/sh".into(), "-c".into(), "exec cat".into()],
                "/tmp",
            )
            .env("PATH", "/usr/bin:/bin")
            .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        Session::spawn(spec, Arc::new(engine)).expect("spawn")
    }

    #[cfg(unix)]
    #[test]
    fn the_pty_half_of_a_resize_never_waits_for_the_emulator() {
        let temp = tempfile::tempdir().unwrap();
        let mut session = session(temp.path());
        // A long reflow in progress: the screen lock is held elsewhere.
        let screen = Arc::clone(&session.shared);
        let (held_tx, held_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let holder = std::thread::spawn(move || {
            let _screen = screen.screen.lock().unwrap();
            held_tx.send(()).unwrap();
            let _ = release_rx.recv();
        });
        held_rx.recv().unwrap();
        // Callers hold the Registry lock across this half; it must not block
        // on the screen, or one terminal's reflow stalls every session.
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let reflow = session.resize_pty(100, 30).expect("resize");
                done_tx.send(reflow.is_some()).unwrap();
            });
            let owed = done_rx
                .recv_timeout(Duration::from_secs(5))
                .expect("resize_pty waited for the emulator");
            assert!(owed, "a live session owes its emulator the reflow");
            release_tx.send(()).unwrap();
        });
        holder.join().unwrap();
        assert_eq!(session.screen_size(), (80, 24), "not reflowed yet");
        let _ = session.terminate(Duration::from_secs(2));
    }

    #[cfg(unix)]
    #[test]
    fn an_owed_reflow_applies_the_newest_pty_size_once() {
        let temp = tempfile::tempdir().unwrap();
        let mut session = session(temp.path());
        let first = session.resize_pty(100, 30).unwrap().expect("owed");
        let second = session.resize_pty(120, 40).unwrap().expect("owed");
        // The older reflow wins the lock race but must not leave the
        // emulator at a size the PTY no longer has.
        let _ = first.apply();
        assert_eq!(session.screen_size(), (120, 40));
        // The newer one finds nothing left to do.
        session.shared.screen.lock().unwrap().resize(90, 20);
        let _ = second.apply();
        assert_eq!(session.screen_size(), (90, 20), "a spent reflow is a no-op");
        session.resize(132, 42).unwrap();
        assert_eq!(session.screen_size(), (132, 42));
        let _ = session.terminate(Duration::from_secs(2));
    }

    /// End to end through a real PTY: a local program's queries are answered
    /// by the Engine pump, in order, from the palette the App sent, and the
    /// kitty keyboard query is answered because local sessions negotiate it.
    #[cfg(unix)]
    #[test]
    fn a_local_program_gets_its_query_replies_in_order() {
        let temp = tempfile::tempdir().unwrap();
        let out = temp.path().join("replies");
        let done = temp.path().join("done");
        let script = format!(
            "sleep 0.5; stty raw -echo min 0 time 15; \
             printf '\\033]11;?\\033\\\\\\033[>0q\\033[?u\\033[?996n\\033[c'; \
             cat > '{}'; : > '{}'; exec sleep 30",
            out.display(),
            done.display()
        );
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "queries".into(),
            pty: PtySpec::new(vec!["/bin/sh".into(), "-c".into(), script], "/tmp")
                .env("PATH", "/usr/bin:/bin")
                .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, Arc::new(engine)).expect("spawn");
        session.apply_terminal_palette(Some(diri_proto::TerminalPalette {
            appearance: diri_proto::TerminalAppearance::Light,
            foreground: [0x20, 0x20, 0x20],
            background: [0xfa, 0xfb, 0xfc],
            cursor: [0x20, 0x20, 0x20],
            ansi: [[0; 3]; 16],
        }));
        let deadline = Instant::now() + Duration::from_secs(20);
        while !done.exists() {
            assert!(
                Instant::now() < deadline,
                "the program never finished reading"
            );
            std::thread::sleep(Duration::from_millis(50));
        }
        let replies = String::from_utf8(std::fs::read(&out).unwrap()).unwrap();
        assert_eq!(
            replies,
            format!(
                "\x1b]11;rgb:fafa/fbfb/fcfc\x1b\\\x1bP>|{TERMINAL_VERSION}\x1b\\\x1b[?0u\x1b[?997;2n\x1b[?62;22c"
            )
        );
        let _ = session.terminate(Duration::from_secs(2));
    }
}

#[cfg(test)]
mod prompt_title_tests {
    use super::*;

    #[test]
    fn terminal_prompt_capture_survives_screen_timing_but_ignores_dialog_answers() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let engine = Arc::new(engine);
        for (index, initial) in [
            SessionStatus::Starting,
            SessionStatus::Idle,
            SessionStatus::Working,
            SessionStatus::NeedsInput(diri_proto::NeedsInputKind::Permission),
            SessionStatus::NeedsInput(diri_proto::NeedsInputKind::Question),
        ]
        .into_iter()
        .enumerate()
        {
            let spec = SessionSpec {
                id: format!("prompt-{index}"),
                pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
                manifest_id: "codex".into(),
                authority: Authority::ScreenPrimary,
                logs_dir: temp.path().to_path_buf(),
                holder: None,
                remote: None,
                defer_launch: true,
            };
            // Keep the real Session input/reducer path, but hold input in the
            // pre-launch queue so a PTY pump cannot race our status timeline.
            let session = Session {
                shared: new_shared(
                    &spec,
                    OutputLog::writer(temp.path(), &spec.id).unwrap(),
                    &engine,
                    true,
                ),
                transport: Transport::Held(HolderClient::new(temp.path().join("unused.sock"))),
                pump: None,
                manifest_id: spec.manifest_id.clone(),
                deferred: Some(Arc::new(DeferredLaunch::new())),
            };
            *session.shared.status.lock().unwrap() = initial.clone();
            for byte in b"Fix chat naming" {
                session.write_input(&[*byte]).unwrap();
            }
            // A screen repaint can change the status between typing and Enter.
            *session.shared.status.lock().unwrap() = SessionStatus::Working;
            session.write_input(b"\r").unwrap();
            if matches!(initial, SessionStatus::NeedsInput(_)) {
                assert_eq!(session.view().title, None);
                session.write_input(b"Real conversation prompt").unwrap();
                session.write_input(b"\r").unwrap();
                assert_eq!(
                    session.view().title.as_deref(),
                    Some("Real conversation prompt")
                );
            } else {
                assert_eq!(session.view().title.as_deref(), Some("Fix chat naming"));
            }
        }
    }

    #[test]
    fn committed_utf8_prompt_becomes_a_title_candidate() {
        let mut input = PromptInputState::default();
        assert!(input.observe("修".as_bytes()).is_none());
        assert!(input.observe("复 remote attach".as_bytes()).is_none());
        assert_eq!(input.observe(b"\r").as_deref(), Some("修复 remote attach"));
    }

    #[test]
    fn bracketed_paste_and_edits_are_normalized_before_submit() {
        let mut input = PromptInputState::default();
        input.observe(b"wrong");
        input.observe(&[0x15]);
        input.observe(b"\x1b[200~repair remote titles\x1b[201~");
        input.observe(&[0x7f]);
        input.observe(b"e");
        assert_eq!(
            input.observe(b"\r").as_deref(),
            Some("repair remote titlee")
        );
    }
}

#[cfg(test)]
mod grid_wake_tests {
    #[test]
    fn negotiated_unknown_keyboard_is_not_legacy_and_reseed_does_not_reuse_flags() {
        use super::RemoteKeyboardProjection;
        use diri_proto::remote_pty::InputModes;
        use diri_proto::terminal_input::KeyboardState;
        let enhanced = KeyboardState {
            enhancements: Some(5.try_into().unwrap()),
            ..Default::default()
        };
        let mut old = RemoteKeyboardProjection {
            required: true,
            ..Default::default()
        };
        old.staged = Some(InputModes {
            sequence: 2,
            keyboard: Some(enhanced),
        });
        assert!(old.state_for(2).is_err());
        old.staged = Some(InputModes {
            sequence: 2,
            keyboard: None,
        });
        assert!(old.state_for(2).is_err());
        old.staged = Some(InputModes {
            sequence: 2,
            keyboard: Some(enhanced.legacy_projection()),
        });
        assert_eq!(old.state_for(2).unwrap().unwrap().enhancements, None);
        let mut new = RemoteKeyboardProjection {
            required: true,
            enhanced: true,
            ..Default::default()
        };
        new.staged = Some(InputModes {
            sequence: 2,
            keyboard: Some(enhanced),
        });
        new.commit(new.state_for(2).unwrap());
        new.staged = Some(InputModes {
            sequence: 3,
            keyboard: None,
        });
        assert_eq!(new.committed, Some(enhanced));
        assert!(new.state_for(4).is_err());
        new.commit(new.state_for(3).unwrap());
        assert_eq!(new.committed, None);
        assert!(
            new.state_for(3).is_err(),
            "committed prefixes cannot be reused"
        );
    }

    #[test]
    fn remote_keyboard_state_is_unknown_until_matching_grid_commit() {
        use super::RemoteKeyboardProjection;
        use diri_proto::remote_pty::InputModes;
        use diri_proto::terminal_input::KeyboardState;
        let state = KeyboardState {
            enhancements: None,
            application_cursor_keys: true,
            application_keypad: false,
        };
        let mut projection = RemoteKeyboardProjection {
            required: true,
            ..Default::default()
        };
        assert!(projection.state_for(8).is_err());
        projection.staged = Some(InputModes {
            sequence: 8,
            keyboard: Some(state),
        });
        assert_eq!(projection.committed, None);
        assert!(projection.state_for(7).is_err());
        let matched = projection.state_for(8).unwrap();
        assert_eq!(
            projection.committed, None,
            "validation alone must not publish"
        );
        projection.commit(matched);
        assert_eq!(projection.committed, Some(state));
        assert!(projection.staged.is_none());
        projection = RemoteKeyboardProjection {
            required: true,
            ..Default::default()
        };
        assert!(
            projection.state_for(8).is_err(),
            "reconnect does not reuse old state"
        );
        assert_eq!(
            RemoteKeyboardProjection::default().state_for(8).unwrap(),
            None
        );
    }

    use std::time::Duration;

    use super::{GridWake, INTERACTIVE_GRID_BUDGET};

    #[test]
    fn grid_waiter_sleeps_until_a_real_change_and_coalesces_generations() {
        let wake = GridWake::new();
        let observed = wake.generation();
        let notifier = wake.clone();
        let thread = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            notifier.notify();
            notifier.notify();
        });

        let changed = wake.wait_for_change(observed, Duration::from_secs(1));
        thread.join().expect("notifier");
        assert!(changed.generation > observed);
        assert!(!changed.interactive);

        // The waiter may wake after the first notification while the notifier
        // advances the generation again. Catch up to the latest coalesced
        // generation before asserting that a quiet source stays asleep.
        let latest = wake.wait_for_change(changed.generation, Duration::ZERO);
        assert_eq!(latest.generation, wake.generation());
        assert!(!latest.interactive);
        assert_eq!(
            wake.wait_for_change(latest.generation, Duration::from_millis(5)),
            latest
        );
    }

    #[test]
    fn interactive_priority_covers_a_bounded_number_of_grid_changes_then_expires() {
        let wake = GridWake::new();
        let observed = wake.generation();
        wake.prioritize_interactive_changes();

        let unchanged = wake.wait_for_change(observed, Duration::from_millis(1));
        assert_eq!(unchanged.generation, observed);
        assert!(!unchanged.interactive);

        // A trailing change already in flight, then the terminal's response
        // in up to `ECHO_PUBLICATIONS` parts.
        let mut generation = observed;
        for _ in 0..INTERACTIVE_GRID_BUDGET {
            wake.notify();
            let changed = wake.wait_for_change(generation, Duration::from_secs(1));
            assert!(changed.generation > generation);
            assert!(changed.interactive);
            generation = changed.generation;
            wake.consume_interactive_priority();
        }

        wake.notify();
        let background = wake.wait_for_change(generation, Duration::from_secs(1));
        assert!(!background.interactive);
    }
}

#[cfg(test)]
mod progress_tests {
    use super::*;
    use diri_proto::{TerminalProgress, TerminalProgressState as State};

    fn remote_shell(id: &str) -> (tempfile::TempDir, Arc<ManifestEngine>, Arc<Shared>) {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: id.into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let log = OutputLog::open(temp.path(), &spec.id, 4096, 1 << 20, false).unwrap();
        let shared = new_shared(&spec, log, &engine, true);
        (temp, Arc::new(engine), shared)
    }

    fn published(shared: &Shared) -> Option<TerminalProgress> {
        shared.progress.lock().unwrap().published
    }

    fn progress(state: State, percent: u8) -> Option<TerminalProgress> {
        Some(TerminalProgress { state, percent })
    }

    /// Feeds live output through the remote path, the one every transport
    /// shares from the parsed screen onward.
    fn feed(engine: &ManifestEngine, shared: &Shared, seq: &mut u64, end: &mut u64, bytes: &[u8]) {
        *end = apply_remote_output(shared, engine, "shell", seq, *end, bytes, false, None).unwrap();
    }

    #[test]
    fn claude_spinner_titles_publish_only_a_changed_name() {
        let (_temp, engine, shared) = remote_shell("claude-title");
        let mut screen = shared.screen.lock().unwrap();
        let mut seq = 0;
        let start = shared.state_version.load(Ordering::SeqCst);
        for name in ["Task one", "Task two"] {
            for glyph in ["✻", "✽", "✢", "✳", "✶"].into_iter().cycle().take(100) {
                let title = format!("{glyph} {name}");
                screen.feed(format!("\x1b]0;{title}\x07").as_bytes());
                evaluate_if_screen_changed(&shared, &mut screen, &engine, "claude-code", &mut seq);
                assert_eq!(
                    shared.title.lock().unwrap().as_deref(),
                    Some(title.as_str())
                );
            }
        }
        let changes = shared.state_version.load(Ordering::SeqCst) - start;
        assert_eq!(changes, 2, "record version changes across 200 OSC titles");
    }

    /// `OSC 9;4` maps only busy and a percent onto a program; once it
    /// reports with `OSC 7501`, its record owns progress, as the
    /// specification asks.
    #[test]
    fn a_reporting_program_owns_progress() {
        let (_temp, engine, shared) = remote_shell("program-progress");
        let (mut seq, mut end) = (0, 0);
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;35\x07");
        assert_eq!(shown_progress(&shared), progress(State::Normal, 35));

        let before = shared.state_version.load(Ordering::SeqCst);
        feed(
            &engine,
            &shared,
            &mut seq,
            &mut end,
            b"\x1b]7501;state=working\x07",
        );
        assert_eq!(shown_progress(&shared), None, "indeterminate work");
        assert!(shared.state_version.load(Ordering::SeqCst) > before);

        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;80\x07");
        feed(
            &engine,
            &shared,
            &mut seq,
            &mut end,
            b"\x1b]7501;state=blocked:progress=60\x07",
        );
        assert_eq!(shown_progress(&shared), progress(State::Paused, 60));

        // The program stops reporting: `OSC 9;4` shows again.
        feed(
            &engine,
            &shared,
            &mut seq,
            &mut end,
            b"\x1b]7501;state=clear\x07",
        );
        assert_eq!(shown_progress(&shared), progress(State::Normal, 80));
    }

    #[test]
    fn only_the_program_status_query_is_answered_for_a_remote_terminal() {
        let reply = diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY;
        let mut replies = b"\x1b[?62;22c".to_vec();
        replies.extend_from_slice(reply);
        replies.extend_from_slice(b"\x1b[0n");
        replies.extend_from_slice(reply);
        assert_eq!(program_status_queries(&replies), 2);
        assert_eq!(program_status_queries(b"\x1b[?62;22c"), 0);

        let mut screen = HeadlessScreen::new(80, 24).with_notifications();
        screen.feed(b"\x1b]7501;?\x1b\\\x1b[c");
        assert_eq!(program_status_queries(&screen.take_replies()), 1);
    }

    #[test]
    fn a_build_storm_bumps_the_session_once_per_percent() {
        let (_temp, engine, shared) = remote_shell("progress-storm");
        let (mut seq, mut end) = (0, 0);
        let before = shared.state_version.load(Ordering::SeqCst);
        // Cargo repaints its bar far more often than the percent moves.
        for percent in [10, 10, 10, 10, 11, 11, 11, 12] {
            let report = format!("\x1b]9;4;1;{percent}\x1b\\\r   Building [==>  ] {percent}%");
            feed(&engine, &shared, &mut seq, &mut end, report.as_bytes());
        }
        assert_eq!(published(&shared), progress(State::Normal, 12));
        let bumps = shared.state_version.load(Ordering::SeqCst) - before;
        // Three distinct percents; the reducer may add its own for output
        // activity, but the repeats add nothing.
        let silent = {
            let version = shared.state_version.load(Ordering::SeqCst);
            feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;12\x07");
            shared.state_version.load(Ordering::SeqCst) == version
        };
        assert!(silent, "a repeated percent must not republish");
        assert!(bumps >= 3);
    }

    #[test]
    fn states_map_and_zero_clears() {
        let (_temp, engine, shared) = remote_shell("progress-states");
        let (mut seq, mut end) = (0, 0);
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;35\x07");
        assert_eq!(published(&shared), progress(State::Normal, 35));
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;2\x07");
        assert_eq!(published(&shared), progress(State::Error, 35));
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;4;80\x07");
        assert_eq!(published(&shared), progress(State::Paused, 80));
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;3;50\x07");
        assert_eq!(published(&shared), progress(State::Indeterminate, 0));
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;0;0\x07");
        assert_eq!(published(&shared), None);
        // Junk neither sets nor clears it.
        feed(
            &engine,
            &shared,
            &mut seq,
            &mut end,
            b"\x1b]9;4;1;60\x07\x1b]9;4;9;1\x07",
        );
        assert_eq!(published(&shared), progress(State::Normal, 60));
        // And a plain OSC 9 notification is not progress.
        feed(
            &engine,
            &shared,
            &mut seq,
            &mut end,
            b"\x1b]9;4 tests passed\x07",
        );
        assert_eq!(published(&shared), progress(State::Normal, 60));
    }

    #[test]
    fn progress_ends_with_the_shell_job_that_reported_it() {
        let (_temp, engine, shared) = remote_shell("progress-job");
        let (mut seq, mut end) = (0, 0);
        progress_follows_job(&shared, Some(4242));
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;40\x07");
        // Quiet for far longer than the timeout: a long link step.
        shared.progress.lock().unwrap().reported_at =
            Instant::now().checked_sub(PROGRESS_STALE * 4);
        expire_stale_progress(&shared);
        assert_eq!(published(&shared), progress(State::Normal, 40));
        // The job returns to the prompt without sending `9;4;0`.
        let version = shared.state_version.load(Ordering::SeqCst);
        progress_follows_job(&shared, None);
        assert_eq!(published(&shared), None);
        assert!(shared.state_version.load(Ordering::SeqCst) > version);
        // A job starting does not clear what is reported under it.
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;1;5\x07");
        progress_follows_job(&shared, Some(4343));
        assert_eq!(published(&shared), progress(State::Normal, 5));
    }

    #[test]
    fn progress_nobody_repeats_goes_stale_without_a_job() {
        let (_temp, engine, shared) = remote_shell("progress-stale");
        let (mut seq, mut end) = (0, 0);
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;3\x07");
        expire_stale_progress(&shared);
        assert_eq!(published(&shared), progress(State::Indeterminate, 0));
        shared.progress.lock().unwrap().reported_at =
            Instant::now().checked_sub(PROGRESS_STALE / 2);
        // A repeat of the same report keeps it alive.
        feed(&engine, &shared, &mut seq, &mut end, b"\x1b]9;4;3\x07");
        expire_stale_progress(&shared);
        assert_eq!(published(&shared), progress(State::Indeterminate, 0));
        shared.progress.lock().unwrap().reported_at = Instant::now().checked_sub(PROGRESS_STALE);
        expire_stale_progress(&shared);
        assert_eq!(published(&shared), None);
    }

    /// What the Engine sent the Holder, as raw Bridge bytes.
    #[cfg(unix)]
    fn sent(output: &mut std::os::unix::net::UnixStream) -> Vec<u8> {
        use std::io::Read as _;
        let mut bytes = Vec::new();
        let mut buffer = [0_u8; 4096];
        while let Ok(count) = output.read(&mut buffer) {
            if count == 0 {
                break;
            }
            bytes.extend_from_slice(&buffer[..count]);
        }
        bytes
    }

    #[cfg(unix)]
    #[test]
    fn program_status_queries_are_left_to_a_holder_that_answers_queries() {
        use crate::remote::client::tests::{attached_fixture_client, fixture_ack};
        use diri_proto::remote_pty::QUERY_REPLIES_PROTOCOL_MINOR;
        let reply = diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY;
        let answered = |bytes: &[u8]| bytes.windows(reply.len()).any(|window| window == reply);
        let probe = b"\x1b]7501;?\x1b\\\x1b[c";
        for (minor, capable, engine_answers) in [
            // Every Holder from before query-replies-v1 (forge runs several
            // older builds) leaves the support query to the Engine.
            (QUERY_REPLIES_PROTOCOL_MINOR - 1, false, true),
            (QUERY_REPLIES_PROTOCOL_MINOR - 1, true, true),
            (QUERY_REPLIES_PROTOCOL_MINOR, false, true),
            // A Holder that answers it already did, in order; a second
            // answer would reach the program as stray input.
            (QUERY_REPLIES_PROTOCOL_MINOR, true, false),
        ] {
            let (temp, engine, shared) = remote_shell("status-query");
            let (client, mut output) = attached_fixture_client(temp.path());
            client.observe_hello_capabilities(&fixture_ack(minor, capable));
            let mut seq = 0;
            apply_remote_output(
                &shared,
                &engine,
                "shell",
                &mut seq,
                0,
                probe,
                false,
                Some(&client),
            )
            .unwrap();
            assert_eq!(
                answered(&sent(&mut output)),
                engine_answers,
                "minor {minor}, capability named: {capable}"
            );
        }
    }

    #[test]
    fn replayed_history_is_not_published_until_it_is_live() {
        let (_temp, engine, shared) = remote_shell("progress-replay");
        let mut seq = 0;
        let bytes = b"\x1b]9;4;1;70\x07";
        apply_remote_output(&shared, &engine, "shell", &mut seq, 0, bytes, true, None).unwrap();
        assert_eq!(published(&shared), None);
    }
}

#[cfg(test)]
mod notification_tests {
    use super::*;

    #[test]
    fn remote_notifications_ignore_replay_and_duplicate_offsets_without_changing_status() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "notification-replay".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let log = OutputLog::open(temp.path(), &spec.id, 4096, 8192, false).unwrap();
        let shared = new_shared(&spec, log, &engine, true);
        let mut seq = 0;
        let bytes = b"\x1b]777;notify;Build;Passed\x07";
        let end =
            apply_remote_output(&shared, &engine, "shell", &mut seq, 0, bytes, true, None).unwrap();
        assert!(!shared.screen.lock().unwrap().has_notifications());
        apply_remote_output(&shared, &engine, "shell", &mut seq, end, bytes, false, None).unwrap();
        let events = shared.screen.lock().unwrap().take_notifications();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].body, "Passed");
        assert!(shared.state_version.load(Ordering::SeqCst) > 0);
        apply_remote_output(&shared, &engine, "shell", &mut seq, end, bytes, false, None).unwrap();
        assert!(!shared.screen.lock().unwrap().has_notifications());
        assert_eq!(*shared.status.lock().unwrap(), SessionStatus::Idle);
    }

    #[test]
    fn remote_clipboard_writes_are_decoded_once_and_never_replayed() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "clipboard-replay".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let log = OutputLog::open(temp.path(), &spec.id, 4096, 8192, false).unwrap();
        let shared = new_shared(&spec, log, &engine, true);
        let mut seq = 0;
        // Codex over SSH: `Copied 45 chars` arrives as OSC 52 alone.
        let bytes = b"\x1b]52;c;Y29waWVkIGZyb20gY29kZXg=\x07";
        let end =
            apply_remote_output(&shared, &engine, "shell", &mut seq, 0, bytes, true, None).unwrap();
        assert_eq!(shared.screen.lock().unwrap().take_clipboard(), None);
        let before = shared.state_version.load(Ordering::SeqCst);
        apply_remote_output(&shared, &engine, "shell", &mut seq, end, bytes, false, None).unwrap();
        assert!(shared.state_version.load(Ordering::SeqCst) > before);
        let data = shared.screen.lock().unwrap().take_clipboard().unwrap();
        assert_eq!(
            decode_clipboard(&data).as_deref(),
            Some("copied from codex")
        );
        assert_eq!(shared.screen.lock().unwrap().take_clipboard(), None);
    }

    #[test]
    fn clipboard_payloads_decode_without_padding_and_reject_garbage() {
        assert_eq!(decode_clipboard("aGk=").as_deref(), Some("hi"));
        assert_eq!(decode_clipboard("aGk").as_deref(), Some("hi"));
        assert_eq!(decode_clipboard("not base64!"), None);
    }
}

#[cfg(test)]
mod remote_stop_tests {
    use super::*;

    fn remote_shared(temp: &tempfile::TempDir, id: &str) -> Arc<Shared> {
        let spec = SessionSpec {
            id: id.into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let shared = new_shared(
            &spec,
            OutputLog::writer(temp.path(), &spec.id).unwrap(),
            &ManifestEngine::new(Vec::new()),
            true,
        );
        *shared.remote_grid.lock().unwrap() = Some(RemoteGridState {
            reset_required: false,
            reset_staged: None,
            reset_committed: None,
            keyboard: RemoteKeyboardProjection::default(),
            connection: diri_proto::RemoteConnection {
                state: diri_proto::RemoteConnectionState::Connected,
                since: diri_proto::DateMillis::from(SystemTime::now()),
            },
            mirror: GridMirror::new(),
            revision: 0,
            pending: None,
        });
        shared
    }

    fn connection(shared: &Shared) -> diri_proto::RemoteConnectionState {
        shared
            .remote_grid
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .connection
            .state
    }

    /// Closing a remote tab: the Helper `kill` takes the controller lease, so
    /// the Bridge is revoked and its reconnect refused. That must wait for the
    /// stop, not fail the session (a `remote.connection` incident per close).
    #[test]
    fn a_requested_stop_does_not_fail_the_bridge_it_revokes() {
        use RemoteConnectionDisposition as D;
        let temp = tempfile::tempdir().unwrap();
        let shared = remote_shared(&temp, "stop-revoke");
        assert_eq!(settle_during_stop(&shared, D::Fatal), D::Fatal);
        shared.remote_stopping.store(true, Ordering::SeqCst);
        assert_eq!(settle_during_stop(&shared, D::Fatal), D::Reconnect);
        for other in [D::Continue, D::Reconnect, D::Exited, D::Stopped] {
            assert_eq!(settle_during_stop(&shared, other), other);
        }
    }

    #[test]
    fn a_bridge_closing_after_the_exit_is_not_a_reconnect() {
        use diri_proto::RemoteConnectionState as State;
        let temp = tempfile::tempdir().unwrap();
        let shared = remote_shared(&temp, "stop-exited");
        set_remote_reconnecting(&shared);
        assert_eq!(connection(&shared), State::Reconnecting);
        // The stop's `kill` records the exit while the Bridge is retrying.
        record_remote_exit(
            &shared,
            ProcessExit {
                code: Some(143),
                signal: None,
            },
        );
        assert_eq!(connection(&shared), State::Exited);
        set_remote_reconnecting(&shared);
        set_remote_connection(&shared, State::Reconnecting);
        assert_eq!(connection(&shared), State::Exited);
    }
    #[test]
    fn remote_stop_failure_preserves_only_already_observed_exit() {
        let temp = tempfile::tempdir().unwrap();
        let spec = SessionSpec {
            id: "stop-facts".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let shared = new_shared(
            &spec,
            OutputLog::writer(temp.path(), &spec.id).unwrap(),
            &ManifestEngine::new(Vec::new()),
            true,
        );
        let pending = || std::io::Error::new(std::io::ErrorKind::TimedOut, "stop pending");
        assert_eq!(
            accept_remote_stop_result(&shared, Err(pending()))
                .unwrap_err()
                .kind(),
            std::io::ErrorKind::TimedOut
        );
        assert!(!shared.exited.load(Ordering::SeqCst));
        assert!(shared.exit.lock().unwrap().is_none());
        assert!(
            accept_remote_stop_result(
                &shared,
                Ok(ProcessExit {
                    code: None,
                    signal: None
                })
            )
            .is_err()
        );
        assert!(!shared.exited.load(Ordering::SeqCst));
        assert_eq!(
            accept_remote_stop_result(
                &shared,
                Ok(ProcessExit {
                    code: Some(42),
                    signal: None
                })
            )
            .unwrap(),
            Exit::Code(42)
        );
        assert!(shared.exited.load(Ordering::SeqCst));
        assert_eq!(
            accept_remote_stop_result(&shared, Err(pending())).unwrap(),
            Exit::Code(42)
        );
    }
}

#[cfg(test)]
mod preview_tests {
    use super::*;

    #[test]
    fn legacy_unknown_input_remains_usable_but_enhanced_cache_loss_rejects_every_input_path() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "preview-cold".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "generic".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: true,
        };
        let session = Session {
            shared: new_shared(
                &spec,
                OutputLog::writer(temp.path(), &spec.id).unwrap(),
                &engine,
                true,
            ),
            transport: Transport::Held(HolderClient::new(temp.path().join("unused.sock"))),
            pump: None,
            manifest_id: spec.manifest_id.clone(),
            deferred: Some(Arc::new(DeferredLaunch::new())),
        };
        // Local sessions now negotiate kitty flags; the legacy half of this
        // contract is a parser that cannot (a remote session's mirror).
        *session.shared.screen.lock().unwrap() = HeadlessScreen::new(80, 24);
        session.shared.keyboard_known.store(false, Ordering::SeqCst);
        assert_eq!(session.keyboard_state(), None);
        assert!(session.allows_keyboard_controller(false));
        assert!(session.accepts_keyboard_input(false));
        session.write_input(b"legacy").unwrap();
        session.shared.keyboard_known.store(true, Ordering::SeqCst);
        session
            .shared
            .screen
            .lock()
            .unwrap()
            .restore_keyboard_state(Default::default());
        assert_eq!(session.keyboard_state().unwrap().enhancements, None);
        assert!(session.accepts_keyboard_input(false));
        session.shared.last_hot.store(0, Ordering::Relaxed);
        session.shared.last_interaction.store(0, Ordering::Relaxed);
        let mut enabled = HeadlessScreen::new_with_keyboard_enhancements(80, 24);
        enabled.feed(b"\x1b[>5u");
        let complete = enabled.keyboard_snapshot().unwrap();
        enabled.restore_keyboard_state(Default::default());
        *session.shared.screen.lock().unwrap() = enabled;
        assert_eq!(session.keyboard_state(), None);
        assert!(!session.allows_keyboard_controller(false));
        assert!(session.allows_keyboard_controller(true));
        for capable in [false, true] {
            assert!(!session.accepts_keyboard_input(capable));
        }
        let queued = session
            .deferred
            .as_ref()
            .unwrap()
            .state
            .lock()
            .unwrap()
            .queued_input
            .clone();
        assert!(session.write_input(b"raw").is_err());
        assert!(session.send_text("paste", false).is_err());
        assert!(session.submit_input().is_err());
        assert_eq!(
            session
                .deferred
                .as_ref()
                .unwrap()
                .state
                .lock()
                .unwrap()
                .queued_input,
            queued
        );
        assert_eq!(session.shared.last_hot.load(Ordering::Relaxed), 0);
        assert_eq!(session.shared.last_interaction.load(Ordering::Relaxed), 0);
        assert!(
            session
                .shared
                .screen
                .lock()
                .unwrap()
                .restore_keyboard_snapshot(&complete)
        );
        assert_eq!(
            session
                .keyboard_state()
                .unwrap()
                .enhancements
                .unwrap()
                .bits(),
            5
        );
        assert!(!session.accepts_keyboard_input(false));
        assert!(session.accepts_keyboard_input(true));
    }

    #[test]
    fn a_client_size_ends_the_launch_wait_at_once() {
        // The Swift-era debounce held the exec 120 ms after every proposal.
        // A size now launches at once: the waiting launcher wakes with it.
        let deferred = Arc::new(DeferredLaunch::new());
        let waiter = {
            let deferred = Arc::clone(&deferred);
            std::thread::spawn(move || {
                let size = deferred.wait_for_launch_size((80, 24));
                (size, Instant::now())
            })
        };
        std::thread::sleep(Duration::from_millis(20));
        let proposed = Instant::now();
        assert!(deferred.propose_size(132, 41));
        let (size, woke) = waiter.join().unwrap();
        assert_eq!(size, Some((132, 41)));
        assert!(
            woke.duration_since(proposed) < Duration::from_millis(100),
            "the launch waited {:?} after the size arrived",
            woke.duration_since(proposed)
        );
        // A size arriving while the exec is in flight is handed back to be
        // applied as an ordinary resize.
        assert!(deferred.propose_size(90, 28));
        let handoff = deferred.finish_launch((132, 41)).unwrap();
        assert_eq!(handoff.late_size, Some((90, 28)));
        assert!(!deferred.propose_size(100, 30), "launched: resize instead");
    }

    #[test]
    fn observing_a_deferred_grid_does_not_refresh_activity_or_launch() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "preview-cold".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "generic".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: true,
        };
        let session = Session {
            shared: new_shared(
                &spec,
                OutputLog::writer(temp.path(), &spec.id).unwrap(),
                &engine,
                true,
            ),
            transport: Transport::Held(HolderClient::new(temp.path().join("unused.sock"))),
            pump: None,
            manifest_id: spec.manifest_id.clone(),
            deferred: Some(Arc::new(DeferredLaunch::new())),
        };
        session.shared.last_hot.store(0, Ordering::Relaxed);
        session.shared.screen.lock().unwrap().feed(b"last received");
        let seed = session.preview_seed();
        assert!(seed.grid.is_full_snapshot);
        assert_eq!(session.shared.last_hot.load(Ordering::Relaxed), 0);
        assert_eq!(session.shared.last_interaction.load(Ordering::Relaxed), 0);
        assert!(session.deferred.is_some());
        assert!(session.pump.is_none());
    }
}

#[cfg(test)]
mod remote_connection_tests {
    #[cfg(unix)]
    use super::*;
    #[cfg(unix)]
    use crate::remote::{
        binding::RemoteBindingStore,
        bootstrap::RemoteTarget,
        executor::ProcessExecutor,
        manager::{ArtifactCatalog, InstalledHelper, RemoteManager},
        ssh::SshTransport,
    };
    #[cfg(unix)]
    use diri_proto::{HostEntry, RemoteConnectionState as State};
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;

    #[cfg(unix)]
    fn wait_for(label: &str, mut predicate: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !predicate() {
            assert!(Instant::now() < deadline, "timed out: {label}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    #[cfg(unix)]
    struct ChildGuard(std::process::Child);
    #[cfg(unix)]
    impl Drop for ChildGuard {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    #[cfg(unix)]
    #[test]
    fn bridge_loss_preserves_process_and_grid_until_a_validated_reconnect() {
        for fatal in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            // The fixture process outlives both synthetic SSH bridges. It exits126
            // only after the test requests and observes that actual process exit.
            let mut process = ChildGuard(
                std::process::Command::new("/bin/sh")
                    .args([
                        "-c",
                        "while [ ! -f process-exit ]; do sleep 0.01; done; exit 126",
                    ])
                    .current_dir(temp.path())
                    .spawn()
                    .unwrap(),
            );
            let pid = process.0.id();
            let hello = RemoteMessage::HelloAck(diri_proto::remote_pty::HelloAck {
                protocol: diri_proto::remote_pty::ProtocolVersion::CURRENT,
                holder_build_id: "fixture".into(),
                session_incarnation: "same-incarnation".into(),
                capabilities: diri_proto::remote_pty::ANNOTATED_HOLDER_CAPABILITIES.to_vec(),
                controller_epoch: 1,
                process_state: RemoteProcessState::Running { pid },
                output_offset: 0,
                snapshot_sequence: 1,
                foreground_pid: Some(pid as i32),
                grid_resume: None,
                child_identity: None,
            });
            let mut screen = crate::screen::HeadlessScreen::new(80, 24);
            screen.feed(b"stable remote image");
            let snapshot = RemoteMessage::FullSnapshot(FullSnapshot {
                sequence: 1,
                alt_screen: false,
                bracketed_paste: false,
                mouse: Default::default(),
                grid: screen.full_snapshot(),
            });
            // A capable controller receives the reset boundary before every
            // full snapshot, even when no reset has ever happened.
            let boundary =
                RemoteMessage::TerminalResetState(diri_proto::remote_pty::TerminalResetState {
                    incarnation: "same-incarnation".into(),
                    generation: 0,
                    sequence: 1,
                    output_offset: 0,
                });
            for (name, message) in [
                ("hello.bin", hello),
                ("reset.bin", boundary),
                ("snapshot.bin", snapshot),
                (
                    "modes.bin",
                    RemoteMessage::InputModes(diri_proto::remote_pty::InputModes {
                        sequence: 1,
                        keyboard: Some(diri_proto::terminal_input::KeyboardState {
                            enhancements: None,
                            application_cursor_keys: true,
                            application_keypad: true,
                        }),
                    }),
                ),
                (
                    "fatal.bin",
                    RemoteMessage::Terminal(diri_proto::frames::Frame::input(
                        b"invalid direction".to_vec(),
                    )),
                ),
                (
                    "exit.bin",
                    RemoteMessage::ProcessExit(ProcessExit {
                        code: Some(126),
                        signal: None,
                    }),
                ),
            ] {
                std::fs::write(
                    temp.path().join(name),
                    RemoteCodec::encode(&message).unwrap(),
                )
                .unwrap();
            }
            let fake = temp.path().join("ssh");
            std::fs::write(
                &fake,
                r#"#!/bin/sh
cd "$(dirname "$0")" || exit 1
printf x >> attaches
if mkdir first 2>/dev/null; then
  cat hello.bin modes.bin
  while [ ! -f seed ]; do sleep 0.01; done
  cat reset.bin snapshot.bin
  while [ ! -f disconnect ]; do sleep 0.01; done
else
  # dash (Linux /bin/sh) points an async list's stdin at /dev/null even
  # with an explicit `<&0`, so hand the bridge's stdin over on fd 3.
  exec 3<&0
  cat <&3 > second-stdin.bin &
  while [ ! -f reconnect ]; do sleep 0.01; done
  cat hello.bin modes.bin reset.bin snapshot.bin
  while [ ! -f finish ]; do sleep 0.01; done
  if [ -f fatal ]; then cat fatal.bin; else cat exit.bin; fi
fi
"#,
            )
            .unwrap();
            std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o700)).unwrap();
            let manager = Arc::new(
                RemoteManager::new(
                    ProcessExecutor::new(&fake),
                    ArtifactCatalog::without_artifacts_for_test(),
                    temp.path().join("control"),
                )
                .unwrap(),
            );
            let host = HostEntry {
                transport: Default::default(),
                id: "fixture".into(),
                name: None,
                ssh: "fixture".into(),
                default_cwd: None,
                node: None,
            };
            let helper = InstalledHelper {
                target: RemoteTarget::MacosAarch64,
                build_id: "fixture".into(),
                protocol: diri_proto::remote_pty::ProtocolVersion::CURRENT,
                transport: SshTransport::new(&host, temp.path().join("control/socket"))
                    .with_executable(&fake),
            };
            let (engine, _) =
                ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
            let session = Session::adopt_remote(
                SessionSpec {
                    id: "remote-fixture".into(),
                    pty: PtySpec::new(vec!["/bin/sh".into()], temp.path()),
                    manifest_id: "generic".into(),
                    authority: Authority::ProcessOnly,
                    logs_dir: temp.path().join("logs"),
                    holder: None,
                    remote: None,
                    defer_launch: false,
                },
                RemoteAdoptSpec {
                    manager,
                    helper,
                    token: diri_proto::remote_pty::SessionToken::new("remote-fixture-token")
                        .unwrap(),
                    incarnation: "same-incarnation".into(),
                    binding_store: RemoteBindingStore::new(temp.path().join("bindings")).unwrap(),
                    output_offset: 0,
                },
                Arc::new(engine),
            )
            .unwrap();
            assert!(
                !session.accepts_keyboard_input(true),
                "new enhanced owner requires a validated seed before queueing input"
            );
            assert!(session.write_input(b"must-not-queue-before-seed").is_err());
            wait_for("HelloAck", || session.child_pid() == pid as i32);
            assert_eq!(
                session.view().remote_connection.unwrap().state,
                State::Connecting
            );
            assert!(
                session
                    .shared
                    .remote_grid
                    .lock()
                    .unwrap()
                    .as_ref()
                    .unwrap()
                    .mirror
                    .sequence()
                    .is_none()
            );
            wait_for("staged input modes", || {
                session
                    .shared
                    .remote_grid
                    .lock()
                    .unwrap()
                    .as_ref()
                    .unwrap()
                    .keyboard
                    .staged
                    .is_some()
            });
            assert_eq!(
                session.keyboard_state(),
                None,
                "modes wait for their validated grid"
            );
            std::fs::write(temp.path().join("seed"), "").unwrap();
            wait_for("validated snapshot", || {
                session.view().remote_connection.unwrap().state == State::Connected
            });
            let keyboard = Some(diri_proto::terminal_input::KeyboardState {
                enhancements: None,
                application_cursor_keys: true,
                application_keypad: true,
            });
            assert_eq!(session.keyboard_state(), keyboard);
            let seed = session.preview_seed().grid;
            let connected = session.view().remote_connection.unwrap();
            let version = session.state_version();
            set_remote_connection(&session.shared, State::Connected);
            assert_eq!(
                session.state_version(),
                version,
                "silent/repeated state has no new event"
            );
            assert_eq!(session.view().remote_connection.unwrap(), connected);
            std::fs::write(temp.path().join("disconnect"), "").unwrap();
            wait_for("bridge EOF", || {
                session.view().remote_connection.unwrap().state == State::Reconnecting
            });
            assert_eq!(
                session.keyboard_state(),
                None,
                "EOF clears stale input modes immediately"
            );
            assert_eq!(session.child_pid(), pid as i32);
            assert!(process.0.try_wait().unwrap().is_none());
            assert_eq!(session.preview_seed().grid, seed);
            assert!(!session.view().exited);
            std::fs::write(temp.path().join("reconnect"), "").unwrap();
            wait_for("reconnected snapshot", || {
                session.view().remote_connection.unwrap().state == State::Connected
            });
            // The reconnect offered grid-resume-v1 for the grid it held. This
            // Holder answered without it (as one predating the capability
            // does), and the snapshot that followed seeded the session.
            // The fixture's background `cat` copies stdin to the file on its
            // own schedule, so wait for the whole Hello frame to land.
            let reconnect_hello = || {
                RemoteCodec::new()
                    .feed(&std::fs::read(temp.path().join("second-stdin.bin")).ok()?)
                    .ok()?
                    .into_iter()
                    .next()
            };
            wait_for("reconnect Hello recorded", || reconnect_hello().is_some());
            let Some(RemoteMessage::Hello(second)) = reconnect_hello() else {
                panic!("reconnect Hello");
            };
            let offered = second.grid_resume.expect("resume offered");
            assert_eq!((offered.controller_epoch, offered.base_sequence), (1, 1));
            assert_eq!((offered.cols, offered.rows), (80, 24));
            assert_eq!(session.child_pid(), pid as i32);
            assert_eq!(session.preview_seed().grid, seed);
            assert_eq!(session.keyboard_state(), keyboard);
            if fatal {
                std::fs::write(temp.path().join("fatal"), "").unwrap();
                std::fs::write(temp.path().join("finish"), "").unwrap();
                wait_for("fatal transport", || {
                    session.view().remote_connection.unwrap().state == State::Failed
                });
                assert_eq!(session.keyboard_state(), None);
                assert_eq!(session.view().status, SessionStatus::Unknown);
                assert!(!session.view().exited);
                assert!(!crate::events::satisfies_wait_target(
                    &session.view().status,
                    "exited"
                ));
                assert!(session.shared.exit.lock().unwrap().is_none());
                assert_eq!(session.child_pid(), pid as i32);
                assert_eq!(session.preview_seed().grid, seed);
                assert!(process.0.try_wait().unwrap().is_none());
                assert!(session.write_input(b"never replay").is_err());
                assert!(session.resize(132, 42).is_err());
                assert_eq!(std::fs::read(temp.path().join("attaches")).unwrap(), b"xx");
                continue;
            }
            std::fs::write(temp.path().join("process-exit"), "").unwrap();
            assert_eq!(process.0.wait().unwrap().code(), Some(126));
            std::fs::write(temp.path().join("finish"), "").unwrap();
            wait_for("real exit126 fact", || session.view().exited);
            wait_for("exit clears keyboard modes", || {
                session.keyboard_state().is_none()
            });
            assert_eq!(
                session.view().remote_connection.unwrap().state,
                State::Exited
            );
            assert!(
                matches!(session.view().status, SessionStatus::Exited(info) if info.code == Some(126))
            );
        }
    }
}

#[cfg(test)]
mod repaint_hold_tests {
    use super::*;

    #[test]
    fn a_clear_waits_for_its_redraw_and_the_rewrite_publishes_when_quiet() {
        let opened = Instant::now();
        let mut blank_since = None;
        let erased = repaint_hold(&mut blank_since, opened, 600, 0, false, false, opened);
        let Some(RepaintHold::Erased(until)) = erased else {
            panic!("a blank screen must wait for its redraw: {erased:?}");
        };
        assert_eq!(until, opened + blank_repaint_ceiling());

        // More blank writes do not stretch the grace.
        let later = opened + Duration::from_millis(30);
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 600, 0, false, false, later),
            Some(RepaintHold::Erased(until))
        );

        // The first read of the rewrite, scrolled past where it ends and
        // holding more than before or less, is not a frame on its own.
        for filled in [900, 200] {
            assert_eq!(
                repaint_hold(&mut blank_since, opened, 600, filled, false, false, later),
                Some(RepaintHold::Redrawing(until))
            );
        }
    }

    #[test]
    fn a_partial_erase_gets_one_frame_and_additive_output_none() {
        let opened = Instant::now();
        let mut blank_since = None;
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 600, 400, false, false, opened),
            Some(RepaintHold::Erased(opened + OUTPUT_REPAINT_CEILING))
        );
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 600, 650, false, false, opened),
            None
        );
        // An empty screen staying empty is not an erase.
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 0, 0, false, false, opened),
            None
        );
    }

    #[test]
    fn a_line_edit_has_no_redraw_to_wait_for() {
        let opened = Instant::now();
        let mut blank_since = Some(opened);
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 600, 400, false, true, opened),
            None
        );
        assert_eq!(blank_since, None);
    }

    #[test]
    fn a_closed_synchronized_update_is_whole_however_much_it_erased() {
        let opened = Instant::now();
        let mut blank_since = Some(opened);
        assert_eq!(
            repaint_hold(&mut blank_since, opened, 600, 0, true, false, opened),
            None
        );
        assert_eq!(blank_since, None);
    }
}

#[cfg(test)]
mod echo_request_tests {
    use super::*;

    #[test]
    fn a_typed_key_is_answered_by_output_that_only_adds() {
        let at = Instant::now();
        let request = EchoRequest::for_input(b"a", at);
        assert!(!request.erases);
        assert!(request.answered_by(at, 10, 11, 80, false, false));
        assert!(
            request.answered_by(at, 10, 10, 80, false, false),
            "a cursor move alone"
        );
    }

    #[test]
    fn output_that_loses_cells_after_a_typed_key_is_a_repaint_in_progress() {
        let at = Instant::now();
        let request = EchoRequest::for_input(b"a", at);
        assert!(!request.answered_by(at, 400, 399, 80, false, false));
        assert!(!request.answered_by(at, 400, 0, 80, false, false));
    }

    #[test]
    fn an_editing_key_may_erase_up_to_one_row() {
        let at = Instant::now();
        for key in [&b"\x7f"[..], b"\x08", b"\x17", b"\x15"] {
            let request = EchoRequest::for_input(key, at);
            assert!(request.erases, "{key:?}");
            assert!(
                request.answered_by(at, 100, 99, 80, false, false),
                "{key:?}"
            );
            assert!(
                request.answered_by(at, 100, 20, 80, false, false),
                "{key:?}"
            );
            assert!(
                !request.answered_by(at, 100, 19, 80, false, false),
                "{key:?}: more than a row is a repaint"
            );
        }
    }

    #[test]
    fn output_long_after_the_key_is_not_its_echo() {
        let at = Instant::now();
        let request = EchoRequest::for_input(b"a", at);
        let late = at + ECHO_WINDOW + Duration::from_millis(1);
        assert!(request.expired(late));
        assert!(!request.answered_by(late, 10, 11, 80, false, false));
        assert!(request.answered_by(at + ECHO_WINDOW, 10, 11, 80, false, false));
    }

    #[test]
    fn a_keystroke_buys_a_bounded_number_of_immediate_publications() {
        let mut request = Some(EchoRequest::for_input(b"a", Instant::now()));
        let mut bought = 0;
        while let Some(pending) = request {
            request = pending.spend();
            bought += 1;
        }
        assert_eq!(bought, ECHO_PUBLICATIONS);
    }

    #[test]
    fn any_key_is_answered_by_a_line_edit_that_removed_cells() {
        let at = Instant::now();
        // Up onto a shorter history entry; a letter that ends an
        // autosuggestion; vim's `x`.
        for key in [&b"\x1b[A"[..], b"Q", b"x"] {
            let request = EchoRequest::for_input(key, at);
            assert!(
                request.answered_by(at, 400, 340, 80, false, true),
                "{key:?}"
            );
        }
        let late = at + ECHO_WINDOW + Duration::from_millis(1);
        assert!(!EchoRequest::for_input(b"x", at).answered_by(late, 400, 340, 80, false, true));
    }

    #[test]
    fn a_closed_synchronized_update_answers_even_when_it_removed_cells() {
        let at = Instant::now();
        let request = EchoRequest::for_input(b"a", at);
        assert!(request.answered_by(at, 400, 120, 80, true, false));
        assert!(request.answered_by(at, 400, 0, 80, true, false));
        let late = at + ECHO_WINDOW + Duration::from_millis(1);
        assert!(!request.answered_by(late, 400, 120, 80, true, false));
    }
}

#[cfg(all(test, unix))]
mod returned_to_shell_tests {
    use super::shell_is_back;
    use std::io::Read;
    use std::time::{Duration, Instant};

    #[test]
    fn the_foreground_group_alone_never_says_the_agent_left() {
        assert!(!shell_is_back(true, Some(42), 42, || true));
        assert!(shell_is_back(true, Some(42), 42, || false));
        assert!(!shell_is_back(true, Some(99), 42, || false));
        assert!(!shell_is_back(true, None, 42, || false));
        assert!(!shell_is_back(false, Some(42), 42, || false));
    }

    /// The `returnToLoginShell` wrapper's shape on a real PTY, per shell:
    /// `fish -c` runs the agent in the shell's own group (every Claude launch
    /// under fish was reported as back at its shell ~10 s in), `zsh -i -c`
    /// gives it its own job. Neither may read as returned while the agent
    /// runs, and both must once it is gone and the shell was exec'd again.
    #[test]
    fn a_running_agent_is_not_mistaken_for_its_login_shell() {
        let mut shells: Vec<Vec<&str>> = vec![vec!["/bin/sh"]];
        if std::path::Path::new("/bin/zsh").exists() {
            shells.push(vec!["/bin/zsh", "-f", "-i"]);
        }
        for fish in [
            "/opt/homebrew/bin/fish",
            "/usr/local/bin/fish",
            "/usr/bin/fish",
        ] {
            if std::path::Path::new(fish).exists() {
                shells.push(vec![fish, "--no-config", "-i"]);
                break;
            }
        }
        for shell in shells {
            check_shell(&shell);
        }
    }

    fn check_shell(shell: &[&str]) {
        let mut argv: Vec<String> = shell.iter().map(|arg| (*arg).to_string()).collect();
        // `sleep` stands in for the agent, `exec cat` for the idle login
        // shell the wrapper execs into (same pid, nothing running under it).
        argv.extend(["-c".into(), "sleep 2; exec cat".into()]);
        let spec = crate::pty::PtySpec::new(argv, "/tmp")
            .env("PATH", "/usr/bin:/bin")
            .env("TERM", "xterm-256color")
            .env("HOME", "/tmp");
        let mut pty = crate::pty::Pty::spawn(&spec).expect("spawn shell");
        let child = pty.pid() as i32;
        let mut reader = pty.reader().expect("reader");
        reader.set_nonblocking(true).ok();
        let mut drain = [0u8; 4096];
        let returned = |pty: &crate::pty::Pty| {
            shell_is_back(true, pty.foreground_pgid(), child, || {
                crate::holder::process_tree::has_children(child)
            })
        };

        // While the agent runs: sampled well inside its two seconds.
        let started = Instant::now();
        while started.elapsed() < Duration::from_millis(1400) {
            let _ = reader.read(&mut drain);
            if started.elapsed() > Duration::from_millis(400) {
                assert!(
                    !returned(&pty),
                    "{shell:?}: agent still running but read as returned (fg={:?} child={child})",
                    pty.foreground_pgid()
                );
            }
            std::thread::sleep(Duration::from_millis(50));
        }

        // After it: the shell is back.
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let _ = reader.read(&mut drain);
            if returned(&pty) {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "{shell:?}: agent gone but never read as returned (fg={:?} child={child})",
                pty.foreground_pgid()
            );
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = pty.terminate(Duration::from_millis(500));
    }
}

#[cfg(test)]
mod foreground_program_tests {
    use super::*;

    fn wait_until(what: &str, mut ready: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !ready() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// An Agent typed at a shell prompt is recognised by name, borrows the
    /// shell's status for as long as it holds the foreground, and hands it
    /// back when it leaves; `cd` is followed while the prompt is idle.
    #[cfg(unix)]
    #[test]
    fn a_shell_names_its_foreground_program_and_recognises_an_agent() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(root.join("sub")).unwrap();
        let fake_claude = bin.join("claude");
        // The script itself stays the job's leader, as a real Agent does:
        // `exec sleep` would rename the job `sleep`, correctly.
        std::fs::write(&fake_claude, "#!/bin/sh\necho ready\nread -r line\n").unwrap();
        std::fs::set_permissions(
            &fake_claude,
            std::os::unix::fs::PermissionsExt::from_mode(0o755),
        )
        .unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let logs = root.join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        let spec = SessionSpec {
            id: "foreground-program".into(),
            pty: PtySpec::new(vec!["/bin/sh".into(), "-i".into()], &root)
                .env("PATH", &format!("{}:/usr/bin:/bin", bin.display()))
                .env("PS1", "$ ")
                .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: logs,
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, Arc::new(engine)).expect("spawn");
        let root_text = root.to_string_lossy().into_owned();
        wait_until("the prompt's directory", || {
            session.view().terminal_cwd.as_deref() == Some(root_text.as_str())
        });
        assert_eq!(session.view().foreground_program, None);

        session.write_input(b"claude\r").unwrap();
        wait_until("the Agent to be recognised", || {
            let view = session.view();
            view.foreground_program.as_deref() == Some("claude")
                && view.foreground_agent.as_deref() == Some("claude-code")
        });
        wait_until("the reducer to be lent", || {
            session.shared.reducer.lock().unwrap().foreground_agent() == Some("claude-code")
        });

        session.write_input(b"\x03").unwrap();
        wait_until("the shell to take its status back", || {
            let view = session.view();
            view.foreground_program.is_none()
                && view.foreground_agent.is_none()
                && session
                    .shared
                    .reducer
                    .lock()
                    .unwrap()
                    .foreground_agent()
                    .is_none()
        });
        assert_eq!(session.status(), SessionStatus::Idle);

        session.write_input(b"cd sub\r").unwrap();
        let sub = root.join("sub").to_string_lossy().into_owned();
        wait_until("cd to be followed", || {
            session.view().terminal_cwd.as_deref() == Some(sub.as_str())
        });
        let _ = session.terminate(Duration::from_secs(2));
    }

    #[cfg(unix)]
    /// An Agent with no launch manifest, typed at the prompt, is recognised
    /// by name from the catalog and its status follows its output.
    #[test]
    fn a_shell_recognises_an_agent_known_only_by_name() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let fake_goose = bin.join("goose");
        // Streams a reply for a while after each line, as an Agent does.
        std::fs::write(
            &fake_goose,
            "#!/bin/sh\necho ready\nwhile read -r line; do\n  i=0\n  while [ $i -lt 15 ]; do echo \"working $i\"; sleep 0.1; i=$((i+1)); done\ndone\n",
        )
        .unwrap();
        std::fs::set_permissions(
            &fake_goose,
            std::os::unix::fs::PermissionsExt::from_mode(0o755),
        )
        .unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let logs = root.join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        let spec = SessionSpec {
            id: "foreground-goose".into(),
            pty: PtySpec::new(vec!["/bin/sh".into(), "-i".into()], &root)
                .env("PATH", &format!("{}:/usr/bin:/bin", bin.display()))
                .env("PS1", "$ ")
                .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: logs,
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, Arc::new(engine)).expect("spawn");
        let root_text = root.to_string_lossy().into_owned();
        wait_until("the prompt's directory", || {
            session.view().terminal_cwd.as_deref() == Some(root_text.as_str())
        });

        session.write_input(b"goose\r").unwrap();
        wait_until("the Agent to be recognised", || {
            let view = session.view();
            view.foreground_program.as_deref() == Some("goose")
                && view.foreground_agent.as_deref() == Some("goose")
        });
        wait_until("the reducer to be lent and idle", || {
            session.shared.reducer.lock().unwrap().foreground_agent() == Some("goose")
                && session.status() == SessionStatus::Idle
        });

        session.write_input(b"go\r").unwrap();
        wait_until("its reply to read as work", || {
            session.status() == SessionStatus::Working
        });
        wait_until("its quiet to read as idle", || {
            session.status() == SessionStatus::Idle
        });

        session.write_input(b"\x03").unwrap();
        wait_until("the shell to take its status back", || {
            let view = session.view();
            view.foreground_agent.is_none()
                && session
                    .shared
                    .reducer
                    .lock()
                    .unwrap()
                    .foreground_agent()
                    .is_none()
        });
        let _ = session.terminate(Duration::from_secs(2));
    }

    /// A server started at the prompt reports the port its job listens on,
    /// and stops reporting it when it is interrupted.
    #[test]
    fn a_shell_reports_the_port_its_foreground_job_serves() {
        let python = [
            "/usr/bin/python3",
            "/usr/local/bin/python3",
            "/opt/homebrew/bin/python3",
        ]
        .into_iter()
        .find(|path| {
            std::process::Command::new(path)
                .args(["-c", ""])
                .output()
                .is_ok_and(|output| output.status.success())
        });
        let Some(python) = python else {
            eprintln!("skipped: no python3 to serve a port");
            return;
        };
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let logs = root.join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        let spec = SessionSpec {
            id: "foreground-ports".into(),
            pty: PtySpec::new(vec!["/bin/sh".into(), "-i".into()], &root)
                .env("PATH", "/usr/bin:/bin")
                .env("PS1", "$ ")
                .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: logs,
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, Arc::new(engine)).expect("spawn");
        wait_until("the prompt", || session.view().terminal_cwd.is_some());
        // A free port, released for the server to take.
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        session
            .write_input(format!("{python} -m http.server {port} --bind 127.0.0.1\r").as_bytes())
            .unwrap();
        wait_until("the served port", || {
            session
                .view()
                .foreground_ports
                .iter()
                .any(|info| info.port == i64::from(port))
        });
        session.write_input(b"\x03").unwrap();
        wait_until("the port to leave with the job", || {
            session.view().foreground_ports.is_empty()
        });
        let _ = session.terminate(Duration::from_secs(2));
    }

    fn session_back(session: &Session) -> bool {
        let view = session.view();
        view.foreground_program.is_none()
            && view.foreground_agent.is_none()
            && session
                .shared
                .reducer
                .lock()
                .unwrap()
                .foreground_agent()
                .is_none()
    }

    /// Opt-in: drives the real `claude` CLI typed at a shell prompt and prints
    /// every status change the lent reducer makes, with the rule behind it.
    ///
    /// Needs a signed-in Claude Code on PATH and sends one tiny prompt:
    /// `DIRI_REAL_CLAUDE=1 cargo test -p diri-engine --lib real_claude -- --ignored --nocapture`.
    /// It runs in a fresh temp directory (so Claude asks to trust it first),
    /// and removes that directory afterwards.
    #[test]
    #[ignore = "drives the real claude CLI; set DIRI_REAL_CLAUDE=1"]
    fn real_claude_typed_in_a_shell_reports_its_turn() {
        if std::env::var_os("DIRI_REAL_CLAUDE").is_none() {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let logs = root.join(".logs");
        std::fs::create_dir_all(&logs).unwrap();
        let home = std::env::var("HOME").unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "real-claude".into(),
            pty: PtySpec::new(vec!["/bin/zsh".into(), "-f".into(), "-i".into()], &root)
                .env("HOME", &home)
                .env("USER", &std::env::var("USER").unwrap_or_default())
                .env(
                    "PATH",
                    &format!("{home}/.local/bin:/opt/homebrew/bin:/usr/bin:/bin"),
                )
                .env("TERM", "xterm-256color")
                .env("LANG", "en_US.UTF-8")
                .env("PS1", "$ ")
                .size(120, 40),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: logs,
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, Arc::new(engine)).expect("spawn");
        let started = Instant::now();
        let mut last = String::new();
        let mut log = |session: &Session| -> SessionStatus {
            let status = session.status();
            let view = session.view();
            let rule = session
                .shared
                .reducer
                .lock()
                .unwrap()
                .evidence()
                .and_then(|evidence| evidence.matched_rule_id.clone());
            let line = format!(
                "{status:?} program={:?} agent={:?} rule={rule:?} title={:?}",
                view.foreground_program, view.foreground_agent, view.terminal_title
            );
            if line != last {
                eprintln!("{:>6.2}s {line}", started.elapsed().as_secs_f32());
                last = line;
            }
            status
        };
        let mut run =
            |session: &Session, secs: u64, mut done: Box<dyn FnMut(&SessionStatus) -> bool>| {
                let deadline = Instant::now() + Duration::from_secs(secs);
                while Instant::now() < deadline {
                    if done(&log(session)) {
                        return true;
                    }
                    std::thread::sleep(Duration::from_millis(50));
                }
                false
            };

        std::thread::sleep(Duration::from_millis(500));
        session.write_input(b"claude\r").unwrap();
        // Trust dialog for a fresh folder: a blocker. Claude 2.1 focuses
        // "No, exit" first, so move to "Yes" before Enter.
        let asked = run(
            &session,
            20,
            Box::new(|status| matches!(status, SessionStatus::NeedsInput(_))),
        );
        eprintln!("--- trust prompt seen: {asked}");
        if asked {
            std::thread::sleep(Duration::from_millis(500));
            session.write_input(b"\x1b[B").unwrap();
            std::thread::sleep(Duration::from_millis(300));
            session.write_input(b"\r").unwrap();
        }
        let mut idle_since = None;
        run(
            &session,
            30,
            Box::new(move |status| {
                if *status == SessionStatus::Idle {
                    let since = *idle_since.get_or_insert_with(Instant::now);
                    since.elapsed() > Duration::from_secs(3)
                } else {
                    idle_since = None;
                    false
                }
            }),
        );
        eprintln!("--- sending prompt");
        session
            .write_input(b"Reply with only the word pineapple, no tools.")
            .unwrap();
        std::thread::sleep(Duration::from_millis(400));
        session.write_input(b"\r").unwrap();
        let worked = run(
            &session,
            30,
            Box::new(|status| *status == SessionStatus::Working),
        );
        eprintln!("--- went working: {worked}");
        let mut idle_since = None;
        let settled = run(
            &session,
            90,
            Box::new(move |status| {
                if *status == SessionStatus::Idle {
                    let since = *idle_since.get_or_insert_with(Instant::now);
                    since.elapsed() > Duration::from_secs(3)
                } else {
                    idle_since = None;
                    false
                }
            }),
        );
        eprintln!("--- settled idle: {settled}");
        for line in session
            .screen_lines()
            .iter()
            .filter(|line| !line.trim().is_empty())
        {
            eprintln!("  | {line}");
        }
        session.write_input(b"/exit").unwrap();
        std::thread::sleep(Duration::from_millis(400));
        session.write_input(b"\r").unwrap();
        let back = run(&session, 20, Box::new(|_| session_back(&session)));
        eprintln!("--- back at the shell: {back}");
        let _ = session.terminate(Duration::from_secs(2));
        assert!(worked && settled && back);
    }
}

#[cfg(test)]
mod relaunch_notice_tests {
    use super::*;

    const NOTICE: &str = "Please restart Codex.";

    fn screen(cols: usize, bytes: &[u8]) -> HeadlessScreen {
        let mut screen = HeadlessScreen::new(cols, 12);
        screen.feed(bytes);
        screen
    }

    #[test]
    fn the_notice_at_the_bottom_matches_even_when_wrapped() {
        let text = b"Updating Codex via `npm install -g @openai/codex`...\r\n\r\n\
            added 5 packages\r\n\r\n\xf0\x9f\x8e\x89 Update ran successfully! Please restart Codex.\r\n";
        assert!(shows_relaunch_notice(&screen(80, text), NOTICE));
        // 24 columns splits the notice across two rows.
        assert!(shows_relaunch_notice(&screen(24, text), NOTICE));
    }

    #[test]
    fn an_older_notice_further_up_does_not_match() {
        let text = b"\xf0\x9f\x8e\x89 Update ran successfully! Please restart Codex.\r\n\
            $ codex\r\nToken usage: total=1\r\nTo continue this session, run codex resume 1\r\n\
            $ \r\nbye\r\n";
        assert!(!shows_relaunch_notice(&screen(80, text), NOTICE));
    }
}

#[cfg(test)]
mod remote_reconnect_delay_tests {
    use super::*;

    #[test]
    fn unreachable_holders_back_off_past_the_live_ceiling() {
        let mut delay = REMOTE_RECONNECT_MIN;
        for attempt in 1..REMOTE_UNREACHABLE_ATTEMPTS {
            delay = next_remote_reconnect_delay(delay, attempt);
        }
        assert_eq!(delay, REMOTE_RECONNECT_MAX);
        for attempt in REMOTE_UNREACHABLE_ATTEMPTS..REMOTE_UNREACHABLE_ATTEMPTS + 8 {
            delay = next_remote_reconnect_delay(delay, attempt);
        }
        assert_eq!(delay, REMOTE_UNREACHABLE_MAX);
    }
}

#[cfg(test)]
mod deferred_input_loss_tests {
    use super::*;

    /// Input typed before a deferred exec is acknowledged at once and
    /// flushed after the exec. When the exec fails there is nothing to flush
    /// into: the session records how much accepted input was lost, and later
    /// input is refused as undelivered instead of being queued forever.
    #[test]
    fn a_failed_deferred_launch_reports_the_queued_input_it_lost() {
        let temp = tempfile::tempdir().unwrap();
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        let spec = SessionSpec {
            id: "s_lost_launch_input".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: Some(HolderConfig {
                holders_dir: temp.path().join("holders"),
                executable: temp.path().join("no-such-holder"),
            }),
            remote: None,
            defer_launch: true,
        };
        let session = Session::spawn(spec, Arc::new(engine)).unwrap();
        session.write_input(b"echo typed early\r").unwrap();
        assert_eq!(session.lost_launch_input(), 0);

        assert!(session.launch_at(80, 24));
        // A Holder that cannot run fails the launch at once; the deadline
        // only bounds how long a loaded runner may take to get there.
        let deadline = Instant::now() + HOLDER_READY_TIMEOUT + Duration::from_secs(10);
        while session.lost_launch_input() == 0 {
            assert!(Instant::now() < deadline, "launch failure never reported");
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            session.lost_launch_input(),
            b"echo typed early\r".len() as u64
        );

        let error = session
            .write_raw(b"late")
            .expect_err("no child will ever read this");
        let partial = error
            .get_ref()
            .and_then(|cause| cause.downcast_ref::<PartialInputDelivery>())
            .expect("a delivery count");
        assert_eq!((partial.delivered, partial.total), (0, 4));
    }
}

#[cfg(test)]
mod lifecycle_transition_tests {
    use super::*;

    fn engine() -> Arc<ManifestEngine> {
        let (engine, _) = ManifestEngine::load_dir(&crate::detect::bundled_manifest_dir()).unwrap();
        Arc::new(engine)
    }

    fn unreachable_held(temp: &Path, deferred: bool) -> Session {
        let spec = SessionSpec {
            id: "held".into(),
            pty: PtySpec::new(vec!["/bin/sh".into()], "/tmp"),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: deferred,
        };
        Session {
            shared: new_shared(
                &spec,
                OutputLog::writer(temp, &spec.id).unwrap(),
                &engine(),
                true,
            ),
            transport: Transport::Held(HolderClient::new(temp.join("unused.sock"))),
            pump: None,
            manifest_id: spec.manifest_id.clone(),
            deferred: deferred.then(|| Arc::new(DeferredLaunch::new())),
        }
    }

    #[test]
    fn a_failed_stop_does_not_claim_the_next_exit() {
        let temp = tempfile::tempdir().unwrap();
        let mut session = unreachable_held(temp.path(), false);
        assert!(session.terminate(Duration::ZERO).is_err());
        assert!(
            !session.shared.terminate_requested.load(Ordering::SeqCst),
            "an outside kill after a failed stop must still read as an interruption"
        );
        assert!(interrupted_exit(
            &session.shared,
            Some(Exit::Signal(diri_platform::signals::SIGKILL))
        ));
    }

    #[test]
    fn a_cancelled_deferred_launch_exits_like_any_other_child() {
        let temp = tempfile::tempdir().unwrap();
        let mut session = unreachable_held(temp.path(), true);
        let exit = session.terminate(Duration::ZERO).unwrap();
        assert!(session.shared.exited.load(Ordering::SeqCst));
        assert_eq!(*session.shared.exit.lock().unwrap(), Some(exit));
        assert!(matches!(
            session.status(),
            SessionStatus::Exited(diri_proto::ExitInfo {
                interrupted: false,
                ..
            })
        ));
    }

    #[cfg(unix)]
    #[test]
    fn input_queued_while_frozen_reaches_the_pty_before_later_input() {
        let temp = tempfile::tempdir().unwrap();
        let out = temp.path().join("typed");
        let spec = SessionSpec {
            id: "gate".into(),
            pty: PtySpec::new(
                vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    format!("stty -echo; exec cat > '{}'", out.display()),
                ],
                "/tmp",
            )
            .env("PATH", "/usr/bin:/bin")
            .size(80, 24),
            manifest_id: "shell".into(),
            authority: Authority::ProcessOnly,
            logs_dir: temp.path().to_path_buf(),
            holder: None,
            remote: None,
            defer_launch: false,
        };
        let mut session = Session::spawn(spec, engine()).expect("spawn");
        session.set_hibernated(true).unwrap();
        assert!(session.is_hibernated());
        session.write_input(b"one\n").unwrap();
        // A wake is mid-drain: input arriving now must queue behind what is
        // still being flushed, never overtake it.
        {
            let mut gate = session.shared.input_gate.lock().unwrap();
            let InputGate::Frozen(queued) = std::mem::take(&mut *gate) else {
                panic!("the gate was not frozen");
            };
            *gate = InputGate::Draining(queued);
        }
        assert!(!session.is_hibernated());
        session.write_input(b"two\n").unwrap();
        assert!(!out.exists() || std::fs::read(&out).unwrap().is_empty());
        // Re-freezing mid-drain keeps everything queued, in order.
        session.set_hibernated(true).unwrap();
        session.set_hibernated(false).unwrap();
        session.write_input(b"three\n").unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let typed = std::fs::read_to_string(&out).unwrap_or_default();
            if typed == "one\ntwo\nthree\n" {
                break;
            }
            assert!(Instant::now() < deadline, "typed {typed:?}");
            std::thread::sleep(Duration::from_millis(10));
        }
        session.terminate(Duration::from_secs(1)).unwrap();
    }
}

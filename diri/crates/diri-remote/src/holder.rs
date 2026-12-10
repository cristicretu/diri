//! One PTY, terminal parser, process tree and controller per Holder process.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use diri_proto::frames::{Frame, FrameType, MAX_FRAME_BYTES};
use diri_proto::remote_pty::{
    ANNOTATED_HOLDER_CAPABILITIES, ControlGranted, ControlRevoked,
    FOREGROUND_PROCESS_PROTOCOL_MINOR, ForegroundProcess, FullSnapshot, GRID_RESUME_PROTOCOL_MINOR,
    GridDelta, GridResume, GridResumeDecline, GridResumeOutcome, Hello, HelloAck, ImageChunk,
    ImageResponse, LaunchRequest, LaunchResult, ProcessExit, RemoteCodec, RemoteError,
    RemoteMessage, RemoteProcessState, ScrollbackResponse, validate_terminal_dimensions,
};
use diri_pty::{Exit, ExitWatcher, Pty, PtySpec, PtyStream};
use diri_terminal_state::HeadlessScreen;
use serde::{Deserialize, Serialize};

use crate::BUILD_ID;
use crate::output_log::OutputLog;
use crate::paths::{SessionPaths, StatePaths, open_private_truncate};
use crate::state::{
    SessionState, acquire_lock, authenticate, initialize_auth, random_hex, read_state,
    remove_stale_socket, write_state,
};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(5);
/// One 120 Hz display interval. Remote links still coalesce sustained output,
/// but never force a ProMotion client down to 60 fps.
const DIFF_COALESCE: Duration = Duration::from_millis(8);
/// How long the PTY must stay quiet before a pending diff is published on
/// its leading edge, once [`DIFF_COALESCE`] has passed since the last one.
///
/// A PTY read cannot say a burst is over, so waiting out the whole interval
/// put ~8 ms between every lone piece of output nobody typed for (a
/// background program's line, a spinner tick) and the controller. A short
/// quiet window still folds in a write that spans several reads, or several
/// writes issued back to back. See [`grid_due`].
const OUTPUT_QUIET: Duration = Duration::from_millis(1);
const INTERACTIVE_GRID_BUDGET: u8 = 2;
/// How long a destructive repaint's redraw may take to arrive, from when the
/// batch that erased opened. The local Engine pump's partial-repaint ceiling,
/// and the most any output is coalesced. A keystroke's fast path does not
/// bypass it: publishing the erase alone is the flash this hold prevents.
const REPAINT_HOLD: Duration = Duration::from_millis(16);
const MAX_OUTBOUND_BYTES: usize = 20 << 20;
/// Input queued for the PTY past which this Holder stops reading its
/// controller: a program that is not reading its terminal pushes back through
/// the attach socket, the Bridge and SSH to the Engine instead of failing the
/// session. Also the most query replies are queued behind.
const MAX_PENDING_INPUT_BYTES: usize = 1 << 20;
/// The hard bound on queued PTY input. Reading stops at
/// [`MAX_PENDING_INPUT_BYTES`], so at most one more read's worth of frames
/// (the codec holds at most one partial frame) can arrive on top of it.
const MAX_BACKLOGGED_INPUT_BYTES: usize = MAX_PENDING_INPUT_BYTES + MAX_FRAME_BYTES + (64 << 10);
/// How much raw output may accumulate before it is framed for the client.
const OUTPUT_FRAME_BYTES: usize = 64 << 10;
const REPLAY_BUDGET_BYTES: usize = 4 << 20;
const PERSIST_OFFSET_INTERVAL: u64 = 1 << 20;
/// Backoff bounds for a failed metadata checkpoint (full disk, quota). Retries
/// ride on the next submission, so a degraded idle Holder still never polls.
const CHECKPOINT_RETRY_MIN: Duration = Duration::from_millis(500);
const CHECKPOINT_RETRY_MAX: Duration = Duration::from_secs(30);
/// Backoff bounds for a failed `accept` (EMFILE, ENFILE, ENOBUFS). The
/// listener stays readable while the backlog waits, so it leaves the poll set
/// for this long instead of spinning.
const ACCEPT_RETRY_MIN: Duration = Duration::from_millis(10);
const ACCEPT_RETRY_MAX: Duration = Duration::from_secs(1);

/// The largest grid publication the Holder can produce: a full snapshot of
/// `MAX_TERMINAL_CELLS` cells with no two neighbours alike (one RLE run per
/// cell), the most rows, a history position and the largest annotation
/// block, inside the message's sequence and mode bytes. A terminal of any
/// valid size must always fit one frame, or its snapshot could never be sent.
const WORST_CASE_GRID_MESSAGE_BYTES: usize = {
    use diri_proto::grid::{GridRowCodec, MAX_GRID_METADATA_BYTES};
    use diri_proto::remote_pty::{MAX_TERMINAL_CELLS, MAX_TERMINAL_ROWS};
    let rows = MAX_TERMINAL_ROWS as usize;
    let run_bytes = GridRowCodec::max_row_len(1) - GridRowCodec::max_row_len(0);
    // Message: sequence (u64) and modes (u8).
    9
    // Grid header: cols, rows, cursor col/row (u16 each), flags, row count.
    + 11
    // Every row: its `y` and run count, then one run per cell.
    + rows * (2 + GridRowCodec::max_row_len(0))
    + MAX_TERMINAL_CELLS * run_bytes
    // History position: two u64 varints.
    + 2 * 10
    // Annotation block: version byte, u32 length, bounded JSON.
    + 1 + 4 + MAX_GRID_METADATA_BYTES
};
const _: () = assert!(WORST_CASE_GRID_MESSAGE_BYTES <= MAX_FRAME_BYTES);
const FOREGROUND_PROBE_AFTER_INPUT: Duration = Duration::from_millis(100);
const FOREGROUND_PROBE_WHILE_JOB: Duration = Duration::from_secs(1);

pub const PHASE_ONE_CAPABILITIES: &[diri_proto::remote_pty::RemoteCapability] =
    ANNOTATED_HOLDER_CAPABILITIES;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct HolderStart {
    request: LaunchRequest,
    incarnation: String,
}

pub fn launch(request: LaunchRequest, executable: &std::path::Path) -> io::Result<LaunchResult> {
    request
        .validate()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let roots = StatePaths::resolve()?;
    let paths = roots.session(&request.session_id)?;
    paths.ensure()?;
    let _launch_lock = crate::state::acquire_launch_lock_wait(&paths.launch_lock)?;

    if let Ok(state) = read_state(&paths.state)
        && crate::state::holder_lock_held(&paths.lock)?
        && paths.socket.exists()
    {
        if !authenticate(&paths, &request.session_token)? {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "session token does not match the live Holder",
            ));
        }
        validate_live_build_id(&state.holder_build_id)?;
        let RemoteProcessState::Running { pid } = state.process_state else {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "the requested session already exists and has exited",
            ));
        };
        if !crate::state::process_alive(pid) {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "the requested Agent has exited",
            ));
        }
        return Ok(LaunchResult {
            session_id: state.session_id,
            session_incarnation: state.session_incarnation,
            holder_pid: state.holder_pid,
            process_pid: pid,
            persistence: state.persistence,
        });
    }
    // A Holder still owns this Session, but its socket is not under this
    // command's runtime root (sshd gave the launching SSH session a different
    // `XDG_RUNTIME_DIR`) or it is between bind and unlink. Resetting here
    // would delete the live Holder's state, credentials and output log and
    // start a second Agent beside it; only a dead Session may be reset.
    if crate::state::holder_lock_held(&paths.lock)? {
        return Err(
            diri_proto::remote_pty::RemoteManagementFailure::HolderUnavailable.into_io_error(),
        );
    }
    reset_dead_session(&paths)?;
    initialize_auth(&paths, &request.session_token)?;

    let incarnation = random_hex(16)?;
    let start = HolderStart {
        request,
        incarnation: incarnation.clone(),
    };
    let diagnostics = open_private_truncate(&paths.diagnostics)?;
    let encoded = serde_json::to_vec(&start)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let mut child = if start.request.persistence
        == diri_proto::remote_pty::PersistenceCapability::UserSupervisor
    {
        let start_written = (|| {
            let mut start_file = crate::paths::create_private_file(&paths.holder_start)?;
            start_file.write_all(&encoded)?;
            start_file.sync_all()
        })();
        if let Err(error) = start_written {
            let _ = fs::remove_file(&paths.holder_start);
            return Err(error);
        }
        drop(diagnostics);
        if !crate::persistence::launch_holder(executable, &start.request.session_id, &roots.root)? {
            let _ = fs::remove_file(&paths.holder_start);
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "the detected transient user supervisor is no longer available",
            ));
        }
        None
    } else {
        let mut command = Command::new(executable);
        command
            .arg("__holder")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::from(diagnostics));
        // SAFETY: the closure runs after fork and uses only async-signal-safe
        // syscalls. `setsid` detaches the Holder from the SSH controlling
        // session; capability probing determines whether the host preserves it.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let mut stdin = child.stdin.take().ok_or_else(|| {
            io::Error::new(io::ErrorKind::BrokenPipe, "Holder stdin is unavailable")
        })?;
        stdin.write_all(&encoded)?;
        drop(stdin);
        Some(child)
    };

    let deadline = Instant::now() + STARTUP_TIMEOUT;
    loop {
        if let Ok(state) = read_state(&paths.state)
            && state.session_incarnation == incarnation
            && paths.socket.exists()
        {
            let RemoteProcessState::Running { pid } = state.process_state else {
                return Err(io::Error::other("Holder child exited during launch"));
            };
            return Ok(LaunchResult {
                session_id: state.session_id,
                session_incarnation: state.session_incarnation,
                holder_pid: state.holder_pid,
                process_pid: pid,
                persistence: state.persistence,
            });
        }
        if let Some(child) = child.as_mut()
            && let Some(status) = child.try_wait()?
        {
            return Err(io::Error::other(format!(
                "Holder exited during launch with {status}: {}",
                holder_diagnostic(&paths.diagnostics)
            )));
        }
        if Instant::now() >= deadline {
            if let Some(mut child) = child {
                terminate_process_group(child.id());
                let _ = child.wait();
            } else {
                crate::persistence::cleanup_holder(&start.request.session_id);
                let _ = fs::remove_file(&paths.holder_start);
            }
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "Holder did not become ready within five seconds",
            ));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn validate_live_build_id(holder_build_id: &str) -> io::Result<()> {
    if holder_build_id == BUILD_ID {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "the live Holder uses Helper build {holder_build_id}; this Helper is {BUILD_ID}"
            ),
        ))
    }
}

fn reset_dead_session(paths: &SessionPaths) -> io::Result<()> {
    for path in [
        &paths.socket,
        &paths.state,
        &paths.auth,
        &paths.output,
        &paths.diagnostics,
        &paths.holder_start,
    ] {
        match fs::symlink_metadata(path) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "refusing to reset a symlinked session path",
                ));
            }
            Ok(metadata) if metadata.is_file() || metadata.file_type().is_socket() => {
                fs::remove_file(path)?;
            }
            Ok(_) => {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "refusing to reset an unexpected session path",
                ));
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn holder_diagnostic(path: &std::path::Path) -> String {
    let bytes = fs::read(path).unwrap_or_default();
    let bytes = &bytes[..bytes.len().min(4096)];
    String::from_utf8_lossy(bytes).trim().to_string()
}

pub fn run_from_stdin() -> io::Result<()> {
    let start: HolderStart = read_limited_json(io::stdin().lock(), MAX_FRAME_BYTES)?;
    start
        .request
        .validate()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    Holder::new(start)?.run()
}

pub fn run_from_file(session_id: &str, state_root: &std::path::Path) -> io::Result<()> {
    crate::paths::validate_identifier(session_id)?;
    let roots = StatePaths::from_root(state_root.to_path_buf())?;
    let paths = roots.session(session_id)?;
    crate::paths::reject_symlink(&paths.holder_start)?;
    let result = (|| {
        let file = File::open(&paths.holder_start)?;
        let decoded: io::Result<HolderStart> = read_limited_json(file, MAX_FRAME_BYTES);
        // The file contains the bearer token. Unlink it as soon as the bytes
        // have been consumed, including when decoding or identity validation
        // fails.
        fs::remove_file(&paths.holder_start)?;
        let start = decoded?;
        if start.request.session_id != session_id {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "supervised Holder start identity does not match",
            ));
        }
        Holder::new_with_roots(start, roots)?.run()
    })();
    if let Err(error) = &result
        && let Ok(mut diagnostics) = open_private_truncate(&paths.diagnostics)
    {
        let _ = writeln!(diagnostics, "supervised Holder failed: {error}");
    }
    result
}

/// A tiny per-session reaper waits on a pipe owned only by the Holder. Kernel
/// closure of that pipe is reliable even when the Holder is killed with
/// SIGKILL; the reaper then kills the Agent's independent process group. It
/// owns no socket, PTY, state, or orchestration and is not a supervisor.
pub fn run_process_guard(input: &mut dyn Read, process_pid: u32) -> io::Result<()> {
    if process_pid <= 1 || libc::pid_t::try_from(process_pid).is_err() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "guard process pid is invalid",
        ));
    }
    let mut byte = [0_u8; 1];
    let read_result = loop {
        match input.read(&mut byte) {
            Ok(0) => break Ok(()),
            Ok(_) => continue,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => break Err(error),
        }
    };
    terminate_process_group(process_pid);
    read_result
}

struct ProcessGuard {
    lifetime: Option<ChildStdin>,
    child: Option<Child>,
    watcher: Option<ExitWatcher>,
}

impl ProcessGuard {
    fn spawn(executable: &std::path::Path, process_pid: u32) -> io::Result<Self> {
        let mut command = Command::new(executable);
        command
            .arg("__process-guard")
            .arg(process_pid.to_string())
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // SAFETY: the post-fork closure invokes only the async-signal-safe
        // `setsid` syscall. The guard must not share the Holder's process group,
        // otherwise a Holder group kill could remove the only Agent reaper.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let lifetime = child.stdin.take().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::BrokenPipe,
                "process guard stdin is unavailable",
            )
        })?;
        let watcher = ExitWatcher::new(child.id())?;
        Ok(Self {
            lifetime: Some(lifetime),
            child: Some(child),
            watcher: Some(watcher),
        })
    }

    fn watcher_fd(&self) -> Option<i32> {
        self.watcher.as_ref().map(ExitWatcher::as_raw_fd)
    }

    fn finish(&mut self) -> io::Result<()> {
        drop(self.lifetime.take());
        self.watcher = None;
        let Some(mut child) = self.child.take() else {
            return Ok(());
        };
        let status = child.wait()?;
        if status.success() {
            Ok(())
        } else {
            Err(io::Error::other(format!(
                "Agent process guard exited with {status}"
            )))
        }
    }

    fn take_unexpected_exit(&mut self) -> io::Result<Option<ExitStatus>> {
        let Some(child) = self.child.as_mut() else {
            return Ok(None);
        };
        let Some(status) = child.try_wait()? else {
            return Ok(None);
        };
        self.child = None;
        self.watcher = None;
        self.lifetime = None;
        Ok(Some(status))
    }
}

impl Drop for ProcessGuard {
    fn drop(&mut self) {
        drop(self.lifetime.take());
        self.watcher = None;
        let Some(mut child) = self.child.take() else {
            return;
        };
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => std::thread::sleep(Duration::from_millis(10)),
                Err(_) => break,
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

struct StopState {
    grace_deadline: Option<Instant>,
    flush_deadline: Option<Instant>,
}

struct Holder {
    // Cleanup the Agent before joining metadata persistence, and retain the
    // session lock until both are finished, including on unwinding.
    process_guard: ProcessGuard,
    checkpoint: diri_pty::checkpoint::CheckpointWriter<SessionState>,
    _lock: File,
    paths: SessionPaths,
    listener: UnixListener,
    pty: Pty,
    pty_reader: Option<PtyStream>,
    pty_writer: PtyStream,
    exit_watcher: Option<ExitWatcher>,
    pending_exit: Option<Exit>,
    stop: Option<StopState>,
    screen: HeadlessScreen,
    log: OutputLog,
    state: SessionState,
    connection: Option<Connection>,
    pending_connection: Option<Connection>,
    pending_input: PendingBytes,
    dirty_since: Option<Instant>,
    /// The latest PTY read, which the leading edge waits to go quiet.
    last_output: Option<Instant>,
    /// When the last grid diff went out, which paces the leading edge.
    last_grid_publication: Option<Instant>,
    /// Filled cells when the last batch ended. A batch that leaves fewer is
    /// a repaint caught between its erase and its redraw, and keeps the
    /// whole interval for the redraw to arrive instead of the leading edge.
    published_filled: usize,
    /// Filled cells when the pending batch opened, which is what the last
    /// publication showed.
    batch_filled: usize,
    /// Set while the pending batch holds less than it opened with and is not
    /// a closed synchronized update: a repaint between its erase and its
    /// redraw. The diff waits until this deadline or until all the content
    /// returns; what a line edit may remove no longer counts as complete.
    repaint_hold: Option<Instant>,
    /// Raw output waiting to be framed, and the offset it starts at.
    pending_output: Vec<u8>,
    pending_output_offset: u64,
    interactive_grid_budget: u8,
    last_persisted_offset: u64,
    controller_protocol_minor: u16,
    reset_generation: u64,
    reset_output_offset: u64,
    last_foreground_pid: Option<Option<i32>>,
    foreground_probe_deadline: Option<Instant>,
    degraded: Degraded,
}

/// Persistence and accept failures this Holder survives. A full disk, an
/// exhausted quota or descriptor table must never end the Agent: the PTY and
/// process keep running and only a PTY-fatal condition ends `run`.
#[derive(Default)]
struct Degraded {
    /// The output log refused an append. Appends stop for this Holder's
    /// lifetime (resuming would leave a gap the log cannot represent);
    /// offsets keep advancing in memory, live output still streams, and a
    /// reattach gets the exact grid snapshot without raw replay.
    log: bool,
    /// The checkpoint worker failed. The first submission at or after this
    /// instant replaces it and writes the latest state.
    checkpoint_retry_at: Option<Instant>,
    checkpoint_backoff: Duration,
    /// `accept` failed; the listener leaves the poll set until this instant.
    accept_paused_until: Option<Instant>,
    accept_backoff: Duration,
}

impl Degraded {
    fn checkpoint_due(&self, now: Instant) -> bool {
        self.checkpoint_retry_at.is_some_and(|at| now >= at)
    }
}

fn next_backoff(current: Duration, minimum: Duration, maximum: Duration) -> Duration {
    if current.is_zero() {
        minimum
    } else {
        current.saturating_mul(2).min(maximum)
    }
}

/// One line on the Holder's stderr, which is its diagnostics file. Never
/// `eprintln!`: it panics when stderr itself sits on the full disk.
fn holder_diagnostic_line(message: std::fmt::Arguments<'_>) {
    let _ = writeln!(io::stderr().lock(), "{message}");
}

fn holder_checkpoint(
    paths: &SessionPaths,
) -> io::Result<diri_pty::checkpoint::CheckpointWriter<SessionState>> {
    let state_path = paths.state.clone();
    let metadata_lock = paths.launch_lock.clone();
    diri_pty::checkpoint::CheckpointWriter::new("holder-checkpoint", move |state| {
        let _lock = crate::state::acquire_launch_lock_wait(&metadata_lock)?;
        write_state(&state_path, &state)
    })
}

impl Holder {
    fn new(start: HolderStart) -> io::Result<Self> {
        Self::new_with_roots(start, StatePaths::resolve()?)
    }

    fn new_with_roots(start: HolderStart, roots: StatePaths) -> io::Result<Self> {
        let paths = roots.session(&start.request.session_id)?;
        paths.ensure()?;
        initialize_auth(&paths, &start.request.session_token)?;
        let lock = acquire_lock(&paths.lock)?;
        remove_stale_socket(&paths.socket)?;
        let listener = UnixListener::bind(&paths.socket)?;
        fs::set_permissions(&paths.socket, fs::Permissions::from_mode(0o600))?;
        listener.set_nonblocking(true)?;

        let spec = PtySpec {
            argv: resolve_remote_executable(&start.request.argv, &start.request.environment)?,
            env: start
                .request
                .environment
                .iter()
                .map(|variable| (variable.name.clone(), variable.value.clone()))
                .collect(),
            cwd: start.request.cwd.clone().into(),
            cols: start.request.cols,
            rows: start.request.rows,
        };
        let executable = std::env::current_exe()?;
        let mut pty = Pty::spawn(&spec)?;
        let process_pid = pty.pid();
        let process_guard = match ProcessGuard::spawn(&executable, process_pid) {
            Ok(guard) => guard,
            Err(error) => {
                let _ = pty.terminate(Duration::ZERO);
                return Err(io::Error::new(
                    error.kind(),
                    format!("cannot start Agent process guard: {error}"),
                ));
            }
        };
        // Image tools size their output from the PTY's pixel size; report
        // the cell size this Holder places images with.
        let _ = pty.resize_with_pixels(
            start.request.cols,
            start.request.rows,
            text_area_pixels(start.request.cols, start.request.rows),
        );
        let pty_reader = pty.reader()?;
        pty_reader.set_nonblocking(true)?;
        let pty_writer = pty.writer()?;
        let exit_watcher = ExitWatcher::new(process_pid)?;
        let screen = holder_screen(
            start.request.cols,
            start.request.rows,
            start.request.keyboard_enhancements,
        );
        let log = OutputLog::open(&paths.output)?;
        let mut state = SessionState::new(
            &start.request,
            start.incarnation,
            process_pid,
            pty.child_identity(),
        );
        state.output_offset = log.tail_offset();
        write_state(&paths.state, &state)?;
        let checkpoint = holder_checkpoint(&paths)?;

        Ok(Self {
            checkpoint,
            _lock: lock,
            paths,
            listener,
            process_guard,
            pty,
            pty_reader: Some(pty_reader),
            pty_writer,
            exit_watcher: Some(exit_watcher),
            pending_exit: None,
            stop: None,
            screen,
            log,
            state,
            connection: None,
            pending_connection: None,
            pending_input: PendingBytes::default(),
            dirty_since: None,
            last_output: None,
            last_grid_publication: None,
            published_filled: 0,
            batch_filled: 0,
            repaint_hold: None,
            pending_output: Vec::with_capacity(OUTPUT_FRAME_BYTES),
            pending_output_offset: 0,
            interactive_grid_budget: 0,
            last_persisted_offset: 0,
            controller_protocol_minor: 0,
            reset_generation: 0,
            reset_output_offset: 0,
            last_foreground_pid: None,
            foreground_probe_deadline: None,
            degraded: Degraded::default(),
        })
    }

    fn run(mut self) -> io::Result<()> {
        loop {
            let mut descriptors = Vec::with_capacity(6);
            if self
                .degraded
                .accept_paused_until
                .is_some_and(|until| Instant::now() >= until)
            {
                self.degraded.accept_paused_until = None;
            }
            let listener_index = self.degraded.accept_paused_until.is_none().then(|| {
                descriptors.push(libc::pollfd {
                    fd: self.listener.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                });
                descriptors.len() - 1
            });
            let pty_index = self.pty_reader.as_ref().map(|reader| {
                let index = descriptors.len();
                descriptors.push(libc::pollfd {
                    fd: reader.as_raw_fd(),
                    events: libc::POLLIN
                        | if self.pending_input.is_empty() {
                            0
                        } else {
                            libc::POLLOUT
                        },
                    revents: 0,
                });
                index
            });
            let exit_index = self.exit_watcher.as_ref().map(|watcher| {
                let index = descriptors.len();
                descriptors.push(libc::pollfd {
                    fd: watcher.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                });
                index
            });
            let guard_index = self.process_guard.watcher_fd().map(|fd| {
                let index = descriptors.len();
                descriptors.push(libc::pollfd {
                    fd,
                    events: libc::POLLIN,
                    revents: 0,
                });
                index
            });
            let input_backlogged = self.input_backlogged();
            let connection_index = self.connection.as_ref().map(|connection| {
                let index = descriptors.len();
                descriptors.push(libc::pollfd {
                    fd: connection.stream.as_raw_fd(),
                    // Backpressure: input waits in the socket, not in memory,
                    // while the program is not reading its terminal. Hangup
                    // and error are reported regardless and still read.
                    events: if input_backlogged { 0 } else { libc::POLLIN }
                        | if connection.outbound.is_empty() {
                            0
                        } else {
                            libc::POLLOUT
                        },
                    revents: 0,
                });
                index
            });
            let pending_index = self.pending_connection.as_ref().map(|connection| {
                let index = descriptors.len();
                descriptors.push(libc::pollfd {
                    fd: connection.stream.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                });
                index
            });
            // A failed worker's descriptor stays readable; it leaves the
            // poll set until a retry replaces the writer.
            let checkpoint_index = self.degraded.checkpoint_retry_at.is_none().then(|| {
                descriptors.push(libc::pollfd {
                    fd: self.checkpoint.failure_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                });
                descriptors.len() - 1
            });
            let timeout = self.poll_timeout_ms();
            // SAFETY: `descriptors` owns initialized pollfd entries for the
            // duration of the call. A negative timeout sleeps indefinitely.
            let ready = unsafe {
                libc::poll(
                    descriptors.as_mut_ptr(),
                    descriptors.len() as libc::nfds_t,
                    timeout,
                )
            };
            if ready < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }

            if let Some(index) = checkpoint_index
                && descriptors[index].revents != 0
                && let Err(error) = self.checkpoint.check_error()
            {
                self.checkpoint_failed(&error);
            }
            if let Some(index) = listener_index
                && descriptors[index].revents & libc::POLLIN != 0
            {
                self.accept_connection();
            }
            if let Some(index) = pty_index {
                let events = descriptors[index].revents;
                if events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                    self.drain_pty()?;
                }
                if events & libc::POLLOUT != 0 {
                    self.flush_input()?;
                }
            }
            if let Some(index) = exit_index
                && descriptors[index].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
            {
                self.record_exit()?;
            }
            if let Some(index) = guard_index
                && descriptors[index].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
                && let Some(status) = self.process_guard.take_unexpected_exit()?
            {
                let _ = self.pty.kill_group(libc::SIGKILL);
                // This loop is the terminal's only reader and is about to
                // return: keep reading while reaping, or a child killed
                // mid-output never finishes exiting on macOS (#461).
                let _ = self.pty.wait_draining(diri_pty::KILL_REAP_TIMEOUT);
                return Err(io::Error::other(format!(
                    "Agent process guard exited unexpectedly with {status}"
                )));
            }
            if let Some(index) = connection_index {
                let events = descriptors[index].revents;
                if events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                    self.read_connection()?;
                }
                if events & libc::POLLOUT != 0 {
                    self.flush_connection()?;
                }
            }
            if let Some(index) = pending_index
                && descriptors[index].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
            {
                self.read_pending_connection()?;
            }
            if self.grid_due().is_some_and(|due| {
                (self.interactive_grid_budget > 0 && self.repaint_hold.is_none())
                    || Instant::now() >= due
            }) {
                // Held output goes out with the diff it belongs to.
                self.flush_output()?;
                self.emit_grid_delta()?;
            }
            if self.pty_reader.is_none()
                && let Some(exit) = self.pending_exit.take()
            {
                self.finish_exit(exit)?;
            }
            self.emit_foreground_process()?;
            if self.advance_stop()? {
                return Ok(());
            }
        }
    }

    fn begin_stop(&mut self) -> io::Result<()> {
        if self.stop.is_some() {
            return Ok(());
        }
        let grace_deadline = if self.exit_watcher.is_some() {
            self.pty.kill_group(libc::SIGTERM)?;
            Some(Instant::now() + Duration::from_millis(500))
        } else {
            None
        };
        self.stop = Some(StopState {
            grace_deadline,
            flush_deadline: None,
        });
        Ok(())
    }

    fn advance_stop(&mut self) -> io::Result<bool> {
        let Some(stop) = self.stop.as_mut() else {
            return Ok(false);
        };
        if self.exit_watcher.is_none() {
            stop.grace_deadline = None;
        } else if stop
            .grace_deadline
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            // The owner has not reaped the child; its PGID cannot be reused.
            self.pty.kill_group(libc::SIGKILL)?;
            stop.grace_deadline = None;
        }
        if matches!(self.state.process_state, RemoteProcessState::Exited { .. })
            && self.pending_exit.is_none()
            && self.pty_reader.is_none()
        {
            // finish_exit has already flushed tail and genuine facts to disk.
            let deadline = *stop
                .flush_deadline
                .get_or_insert_with(|| Instant::now() + Duration::from_millis(500));
            self.flush_connection()?;
            let drained = self
                .connection
                .as_ref()
                .is_none_or(|connection| connection.sent == connection.outbound.len());
            return Ok(drained || Instant::now() >= deadline);
        }
        Ok(false)
    }

    /// Accepts every waiting connection. A failure never ends the session:
    /// the client retries, and the listener backs off while descriptors or
    /// buffers are exhausted.
    fn accept_connection(&mut self) {
        loop {
            match self.listener.accept() {
                Ok((stream, _)) => {
                    self.degraded.accept_backoff = Duration::ZERO;
                    if let Err(error) = stream.set_nonblocking(true) {
                        holder_diagnostic_line(format_args!(
                            "dropping a connection that cannot be made non-blocking: {error}"
                        ));
                        continue;
                    }
                    self.pending_connection = Some(Connection::new(stream));
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return,
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                    ) => {}
                Err(error) => {
                    self.accept_failed(&error);
                    return;
                }
            }
        }
    }

    fn accept_failed(&mut self, error: &io::Error) {
        if self.degraded.accept_backoff.is_zero() {
            holder_diagnostic_line(format_args!(
                "accept failed, pausing new connections: {error}"
            ));
        }
        let backoff = next_backoff(
            self.degraded.accept_backoff,
            ACCEPT_RETRY_MIN,
            ACCEPT_RETRY_MAX,
        );
        self.degraded.accept_backoff = backoff;
        self.degraded.accept_paused_until = Some(Instant::now() + backoff);
    }

    /// Queues the latest state for the checkpoint worker. A failed worker is
    /// replaced by the first submission after its backoff; until then the
    /// state stays dirty in memory and the next submission carries it.
    fn submit_checkpoint(&mut self) {
        if let Some(retry_at) = self.degraded.checkpoint_retry_at {
            if Instant::now() < retry_at {
                return;
            }
            match holder_checkpoint(&self.paths) {
                // The failed worker has already exited, so dropping it
                // joins at once.
                Ok(writer) => {
                    self.checkpoint = writer;
                    self.degraded.checkpoint_retry_at = None;
                }
                Err(error) => {
                    self.checkpoint_failed(&error);
                    return;
                }
            }
        }
        if let Err(error) = self.checkpoint.submit(self.state.clone()) {
            self.checkpoint_failed(&error);
        }
    }

    fn checkpoint_failed(&mut self, error: &io::Error) {
        let backoff = next_backoff(
            self.degraded.checkpoint_backoff,
            CHECKPOINT_RETRY_MIN,
            CHECKPOINT_RETRY_MAX,
        );
        holder_diagnostic_line(format_args!(
            "session checkpoint failed, retrying in {backoff:?}: {error}"
        ));
        self.degraded.checkpoint_backoff = backoff;
        self.degraded.checkpoint_retry_at = Some(Instant::now() + backoff);
    }

    /// Durably writes exit facts, retrying a failed writer at once; the
    /// final state is the one checkpoint worth an immediate retry. Failure
    /// is recorded, never fatal: `ProcessExit` still reaches the Engine.
    fn persist_exit_state(&mut self) {
        for _ in 0..2 {
            if self.degraded.checkpoint_retry_at.is_some() {
                self.degraded.checkpoint_retry_at = Some(Instant::now());
            }
            self.submit_checkpoint();
            if self.degraded.checkpoint_retry_at.is_some() {
                continue;
            }
            match self.checkpoint.flush() {
                Ok(()) => return,
                Err(error) => self.checkpoint_failed(&error),
            }
        }
    }

    /// Frames whatever output has accumulated.
    ///
    /// Called when it reaches a frame's worth and when the coalescing interval
    /// expires, so held bytes are never delayed longer than a grid diff would
    /// have been. The buffer's allocation is kept for the next batch.
    fn flush_output(&mut self) -> io::Result<()> {
        if self.pending_output.is_empty() {
            return Ok(());
        }
        let pending = std::mem::take(&mut self.pending_output);
        let result = self.queue(RemoteMessage::Terminal(Frame::output(
            self.pending_output_offset,
            &pending,
        )));
        self.pending_output = pending;
        self.pending_output.clear();
        result
    }

    fn drain_pty(&mut self) -> io::Result<()> {
        let Some(mut reader) = self.pty_reader.take() else {
            return Ok(());
        };
        let eof = drain_ready(&mut reader, |bytes| self.consume_output(bytes))?;
        if !eof {
            self.pty_reader = Some(reader);
        }
        Ok(())
    }

    fn consume_output(&mut self, bytes: &[u8]) -> io::Result<()> {
        let offset = self.state.output_offset;
        if !self.degraded.log {
            match self.log.append(bytes) {
                Ok(appended) => debug_assert_eq!(appended, offset),
                Err(error) => {
                    // A full disk or quota must not end the Agent. The log
                    // keeps its last committed prefix; this Holder stops
                    // writing it and replay becomes unavailable.
                    holder_diagnostic_line(format_args!(
                        "output log append failed, raw replay disabled: {error}"
                    ));
                    self.degraded.log = true;
                }
            }
        }
        self.state.output_offset = offset.saturating_add(bytes.len() as u64);
        let now = Instant::now();
        let since = *self.dirty_since.get_or_insert_with(|| {
            self.batch_filled = self.screen.filled_cells();
            now
        });
        let synchronized = self.screen.synchronized_updates_completed();
        self.screen.feed(bytes);
        self.answer_queries();
        self.last_output = Some(Instant::now());
        // A closed synchronized update is a whole frame however much it
        // erased. A keystroke may remove up to one row (backspace, kill
        // line) without being mistaken for a repaint, and a line edit on
        // the cursor's row (a progress line rewritten shorter) has no redraw
        // coming. Neither excuses a batch already held as a repaint: there,
        // a screen one row short, or short only where the cursor is, is a
        // redraw whose end has not been read yet.
        let complete = self.screen.synchronized_updates_completed() != synchronized
            && !self.screen.in_synchronized_update();
        let allowance = if self.interactive_grid_budget > 0 {
            self.screen.size().0
        } else {
            0
        };
        let filled = self.screen.filled_cells();
        self.repaint_hold = (!complete
            && filled < self.batch_filled
            && (self.repaint_hold.is_some()
                || (filled + allowance < self.batch_filled
                    && !self.screen.lost_cells_only_on_cursor_row())))
        .then_some(since + REPAINT_HOLD);
        if self
            .connection
            .as_ref()
            .is_some_and(|connection| connection.epoch.is_some())
        {
            // Held rather than framed here. A PTY hands over about
            // a kilobyte per read, and a frame each meant ten
            // thousand of them for eleven megabytes — a header, a
            // queue entry and a share of a write syscall apiece, on
            // both ends. The loop flushes these on the same
            // interval it already paces grid diffs by, so nothing
            // waits longer than a frame.
            if self.pending_output.is_empty() {
                self.pending_output_offset = offset;
            }
            self.pending_output.extend_from_slice(bytes);
            if self.pending_output.len() >= OUTPUT_FRAME_BYTES {
                self.flush_output()?;
            }
        }
        if self
            .state
            .output_offset
            .saturating_sub(self.last_persisted_offset)
            >= PERSIST_OFFSET_INTERVAL
            || self.degraded.checkpoint_due(now)
        {
            self.submit_checkpoint();
            self.last_persisted_offset = self.state.output_offset;
        }
        Ok(())
    }

    /// Writes the emulator's answers to the program's queries back to it,
    /// at once and in stream order, after the output that asked; the program
    /// is waiting on them. Answers that do not fit the bounded input queue
    /// are dropped: the program's query then times out, exactly as it did
    /// before this Holder answered at all.
    fn answer_queries(&mut self) {
        let replies = self.owed_replies();
        if replies.is_empty()
            || self.pending_input.len().saturating_add(replies.len()) > MAX_PENDING_INPUT_BYTES
        {
            return;
        }
        self.pending_input.push(&replies);
        // A failed write surfaces again on the next poll of the PTY.
        let _ = self.flush_input();
    }

    /// The screen's replies this Holder owes its program. A controller from
    /// before `query-replies-v1` answers `OSC 7501` support queries itself, a
    /// round trip later, so while one is attached those are left to it rather
    /// than answered twice. With no controller attached nobody else would
    /// answer, so the Holder does.
    fn owed_replies(&mut self) -> Vec<u8> {
        let mut replies = self.screen.take_replies();
        let older_controller = self
            .connection
            .as_ref()
            .is_some_and(|connection| connection.epoch.is_some() && !connection.query_replies);
        if older_controller {
            remove_all(
                &mut replies,
                diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY,
            );
        }
        replies
    }

    fn read_connection(&mut self) -> io::Result<()> {
        let Some(mut connection) = self.connection.take() else {
            return Ok(());
        };
        let closed = self.read_messages(&mut connection)?;
        if !closed {
            self.connection = Some(connection);
        }
        Ok(())
    }

    fn read_pending_connection(&mut self) -> io::Result<()> {
        let Some(mut connection) = self.pending_connection.take() else {
            return Ok(());
        };
        let closed = self.read_messages(&mut connection)?;
        if closed {
            return Ok(());
        }
        if connection.epoch.is_some() {
            // Authentication, incarnation, protocol and capability checks all
            // completed before this atomic replacement. An unauthenticated
            // local connector can never revoke a live controller.
            if let Some(mut previous) = self.connection.take() {
                let previous_epoch = previous.epoch.unwrap_or(0);
                let _ = previous.queue(RemoteMessage::ControlRevoked(ControlRevoked {
                    controller_epoch: previous_epoch,
                    reason: "superseded by a newer authenticated attach".into(),
                }));
                // One nonblocking attempt gives a healthy client the explicit
                // revocation without allowing a stale/slow client to delay
                // the atomic controller handoff.
                let _ = previous.flush();
            }
            self.connection = Some(connection);
        } else {
            self.pending_connection = Some(connection);
        }
        Ok(())
    }

    fn read_messages(&mut self, connection: &mut Connection) -> io::Result<bool> {
        let mut buffer = [0_u8; 64 * 1024];
        let mut closed = false;
        loop {
            // Leave further input in the socket until the PTY drains. A peer
            // that hung up is still read to the end: its remaining bytes are
            // bounded by the socket buffer, and it would otherwise report
            // hangup to every poll.
            if connection.epoch.is_some() && self.input_backlogged() && !peer_hung_up(connection) {
                break;
            }
            match connection.stream.read(&mut buffer) {
                Ok(0) => {
                    closed = true;
                    break;
                }
                Ok(count) => {
                    let messages = match connection.codec.feed(&buffer[..count]) {
                        Ok(messages) => messages,
                        Err(error) => {
                            connection.send_fatal("invalid_frame", &error.to_string());
                            closed = true;
                            break;
                        }
                    };
                    let mut messages = messages.into_iter().peekable();
                    while let Some(message) = messages.next() {
                        if connection.epoch.is_some()
                            && resize_superseded(&message, messages.peek())
                        {
                            continue;
                        }
                        if let Err(error) = self.handle_message(connection, message) {
                            if let Some(recoverable) = Recoverable::of(&error) {
                                // The request failed, the session did not:
                                // tell the controller and keep serving it.
                                // Older Engines log non-fatal errors and
                                // continue, as for `slow_client_reseed`.
                                if connection
                                    .queue_error(recoverable.code, &error.to_string(), false)
                                    .is_ok()
                                {
                                    continue;
                                }
                            }
                            let code = if self.stop.is_some()
                                && error.kind() == io::ErrorKind::NotConnected
                            {
                                "session_stopping"
                            } else {
                                "protocol_error"
                            };
                            connection.send_fatal(code, &error.to_string());
                            closed = true;
                            break;
                        }
                    }
                    if closed {
                        break;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    closed = true;
                    break;
                }
            }
        }
        Ok(closed)
    }

    fn handle_message(
        &mut self,
        connection: &mut Connection,
        message: RemoteMessage,
    ) -> io::Result<()> {
        if connection.epoch.is_none() {
            let RemoteMessage::Hello(hello) = message else {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Hello must be the first attach message",
                ));
            };
            return self.handshake(connection, hello);
        }
        let epoch = connection.epoch.expect("checked");
        if epoch != self.state.controller_epoch {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "controller epoch was revoked",
            ));
        }
        if self.stop.is_some() && !matches!(&message, RemoteMessage::StopSession(_)) {
            return Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "session is stopping",
            ));
        }
        match message {
            RemoteMessage::Terminal(frame) => match frame.frame_type {
                FrameType::Input => {
                    let keyboard = self.screen.input_keyboard_state();
                    ensure_keyboard_controller(keyboard, connection.enhanced_keyboard)?;
                    if keyboard.is_none() {
                        return Err(Recoverable::error(
                            "input_rejected",
                            io::ErrorKind::Unsupported,
                            "enhanced keyboard state is unknown",
                        ));
                    }
                    self.write_input(&frame.payload)
                }
                FrameType::Mouse => self.write_input(&frame.payload),
                FrameType::Resize => {
                    let Some((cols, rows)) = frame.resize_payload() else {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "Resize payload must contain exactly two u16 values",
                        ));
                    };
                    if frame.payload.len() != 4 || validate_terminal_dimensions(cols, rows).is_err()
                    {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "Resize dimensions are invalid",
                        ));
                    }
                    self.pty
                        .resize_with_pixels(cols, rows, text_area_pixels(cols, rows))?;
                    self.screen.resize(usize::from(cols), usize::from(rows));
                    // The in-band size report a program asked for (DECSET
                    // 2048) is owed now, not with its next output.
                    self.answer_queries();
                    self.state.cols = cols;
                    self.state.rows = rows;
                    self.state.snapshot_sequence = self.state.snapshot_sequence.saturating_add(1);
                    self.submit_checkpoint();
                    self.queue_snapshot(connection)
                }
                FrameType::Ping => connection.queue(RemoteMessage::Terminal(Frame::pong())),
                FrameType::Scroll => {
                    let Some((direction, lines, col, row)) = frame.scroll_payload() else {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "Scroll payload is invalid",
                        ));
                    };
                    let bytes = self.screen.mouse_wheel(
                        direction == 0,
                        usize::from(lines),
                        usize::from(col),
                        usize::from(row),
                    );
                    self.write_input(&bytes)
                }
                _ => Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "terminal frame is not valid from a controller",
                )),
            },
            RemoteMessage::Signal(signal) => {
                if signal.controller_epoch != epoch || !allowed_signal(signal.signal) {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "signal or controller epoch is invalid",
                    ));
                }
                // A zombie protects the process-group id only until this
                // owner reaps it. ProcessState stays Running while PTY tail
                // drains, so use actual ownership rather than presentation.
                if self.exit_watcher.is_none() {
                    return Err(io::Error::new(
                        io::ErrorKind::NotConnected,
                        "Agent has already been reaped; process group is no longer owned",
                    ));
                }
                self.pty.kill_group(signal.signal)
            }
            RemoteMessage::StopSession(request) => {
                if connection.protocol_minor < diri_proto::remote_pty::STOP_SESSION_PROTOCOL_MINOR
                    || request.controller_epoch != epoch
                {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "stop capability or controller epoch is invalid",
                    ));
                }
                self.begin_stop()
            }
            RemoteMessage::TerminalReset(request) => {
                if !connection.terminal_reset
                    || request.controller_epoch != epoch
                    || request.expected_incarnation != self.state.session_incarnation
                {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "terminal reset capability, incarnation or controller epoch is invalid",
                    ));
                }
                self.publish_screen_boundary(connection, ScreenBoundary::Reset)
            }
            RemoteMessage::TerminalClear(request) => {
                if !connection.terminal_clear
                    || request.controller_epoch != epoch
                    || request.expected_incarnation != self.state.session_incarnation
                {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "terminal clear capability, incarnation or controller epoch is invalid",
                    ));
                }
                // The alternate screen belongs to a full-screen program; a
                // clear that raced into it changes nothing and says nothing.
                if self.screen.is_alt_screen() {
                    return Ok(());
                }
                self.publish_screen_boundary(connection, ScreenBoundary::Clear)
            }
            RemoteMessage::AcquireControl(_) => {
                connection.queue(RemoteMessage::ControlGranted(ControlGranted {
                    controller_epoch: epoch,
                }))
            }
            RemoteMessage::ScrollbackRequest(request) => {
                // Wide terminals answer with fewer rows, so the response
                // always fits one frame; `row_count` says how many.
                let max_rows =
                    request
                        .max_rows
                        .min(diri_proto::remote_pty::max_scrollback_response_rows(
                            usize::from(self.state.cols),
                        ));
                let result = self.screen.scrollback_cells(request.first_row, max_rows);
                connection
                    .queue(RemoteMessage::ScrollbackResponse(ScrollbackResponse {
                        request_id: request.request_id,
                        result,
                    }))
                    .map_err(|error| {
                        Recoverable::error(
                            "scrollback_unavailable",
                            io::ErrorKind::InvalidData,
                            &error.to_string(),
                        )
                    })
            }
            RemoteMessage::TerminalPalette(palette) => {
                if !connection.query_replies {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "query-replies-v1 was not negotiated",
                    ));
                }
                // Color queries are answered from it from now on, attached
                // or not; a program that asked for color-scheme reports
                // (DECSET 2031) is told at once if light/dark changed.
                self.screen.set_palette(Some(palette));
                self.answer_queries();
                Ok(())
            }
            RemoteMessage::ImageRequest(request) => {
                if !connection.inline_images {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "inline-images-v1 was not negotiated",
                    ));
                }
                if connection.outbound.len() > MAX_OUTBOUND_BYTES {
                    return Err(Recoverable::error(
                        "image_unavailable",
                        io::ErrorKind::WouldBlock,
                        "image output queue is full",
                    ));
                }
                let image = self.screen.inline_image(&request.key).map(|image| {
                    ImageChunk::slice(
                        image.format,
                        image.compressed,
                        image.width,
                        image.height,
                        &image.data,
                        request.offset,
                    )
                });
                connection.queue(RemoteMessage::ImageResponse(ImageResponse {
                    request_id: request.request_id,
                    image,
                }))
            }
            RemoteMessage::ReleaseControl(release) => {
                if release.controller_epoch != epoch {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "release uses a stale controller epoch",
                    ));
                }
                Err(io::Error::new(
                    io::ErrorKind::ConnectionAborted,
                    "controller released",
                ))
            }
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "message is not valid from a controller",
            )),
        }
    }

    fn handshake(&mut self, connection: &mut Connection, hello: Hello) -> io::Result<()> {
        if hello.protocol.major != diri_proto::remote_pty::PROTOCOL_MAJOR {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "protocol major does not match",
            ));
        }
        if hello.session_id != self.state.session_id
            || hello
                .expected_incarnation
                .as_ref()
                .is_some_and(|expected| expected != &self.state.session_incarnation)
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "session identity or incarnation does not match",
            ));
        }
        if !authenticate(&self.paths, &hello.session_token)? {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "session authentication failed",
            ));
        }
        if self.stop.is_some() {
            return Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "session is stopping",
            ));
        }
        if hello.protocol.minor < diri_proto::remote_pty::STOP_SESSION_PROTOCOL_MINOR
            && hello
                .required_capabilities
                .contains(&diri_proto::remote_pty::RemoteCapability::StopSession)
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "stop-session-v1 requires protocol minor 12",
            ));
        }
        if let Some(missing) = hello
            .required_capabilities
            .iter()
            .find(|capability| !PHASE_ONE_CAPABILITIES.contains(capability))
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                format!("required capability {missing:?} is unavailable"),
            ));
        }
        let enhanced_requested = hello
            .required_capabilities
            .contains(&diri_proto::remote_pty::RemoteCapability::EnhancedKeyboard);
        let enhanced_keyboard = enhanced_requested
            && hello.protocol.minor >= diri_proto::remote_pty::ENHANCED_KEYBOARD_PROTOCOL_MINOR;
        if enhanced_requested && !enhanced_keyboard {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "enhanced-keyboard-v1 requires protocol minor 14",
            ));
        }
        let reset_requested = hello
            .required_capabilities
            .contains(&diri_proto::remote_pty::RemoteCapability::TerminalReset);
        if reset_requested
            && hello.protocol.minor < diri_proto::remote_pty::TERMINAL_RESET_PROTOCOL_MINOR
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "terminal-reset-v1 requires protocol minor 15",
            ));
        }
        connection.terminal_reset = reset_requested;
        // A clear is announced through the reset boundary, so it needs both.
        let clear_requested = hello
            .required_capabilities
            .contains(&diri_proto::remote_pty::RemoteCapability::TerminalClear);
        if clear_requested
            && (hello.protocol.minor < diri_proto::remote_pty::TERMINAL_CLEAR_PROTOCOL_MINOR
                || !reset_requested)
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "terminal-clear-v1 requires protocol minor 22 and terminal-reset-v1",
            ));
        }
        connection.terminal_clear = clear_requested;
        // Styles are negotiated by name: only a controller that asks for
        // terminal-styles-v1 (and speaks a minor that defines it) gets spans
        // and cursor bits; every other controller gets the legacy grid.
        let styles_requested = hello
            .required_capabilities
            .contains(&diri_proto::remote_pty::RemoteCapability::TerminalStyles);
        if styles_requested
            && hello.protocol.minor < diri_proto::remote_pty::TERMINAL_STYLES_PROTOCOL_MINOR
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "terminal-styles-v1 requires protocol minor 18",
            ));
        }
        connection.terminal_styles = styles_requested;
        // History positions ride the styled grid only, by name, from a minor
        // that defines them. Anyone else gets the exact styled bytes.
        let history_requested = hello
            .required_capabilities
            .contains(&diri_proto::remote_pty::RemoteCapability::GridHistory);
        if history_requested
            && (hello.protocol.minor < diri_proto::remote_pty::GRID_HISTORY_PROTOCOL_MINOR
                || !styles_requested)
        {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "grid-history-v1 requires protocol minor 23 and terminal-styles-v1",
            ));
        }
        connection.grid_history = history_requested;
        connection.inline_images =
            hello.protocol.minor >= diri_proto::remote_pty::INLINE_IMAGES_PROTOCOL_MINOR;
        connection.query_replies =
            hello.protocol.minor >= diri_proto::remote_pty::QUERY_REPLIES_PROTOCOL_MINOR;
        ensure_keyboard_controller(self.screen.input_keyboard_state(), enhanced_keyboard)?;
        connection.enhanced_keyboard = enhanced_keyboard;
        // Judged against the lease as it stands before this attach claims it:
        // the request must name the controller that held it last.
        let grid_resume = hello
            .grid_resume
            .as_ref()
            .filter(|_| hello.protocol.minor >= GRID_RESUME_PROTOCOL_MINOR)
            .map(|request| (request.base_sequence, self.resume_grid(request)));
        let epoch = self
            .state
            .controller_epoch
            .checked_add(1)
            .ok_or_else(|| io::Error::other("controller epoch exhausted"))?;
        self.state.controller_epoch = epoch;
        connection.epoch = Some(epoch);
        connection.protocol_minor = hello.protocol.minor;
        self.controller_protocol_minor = hello.protocol.minor;
        let foreground_pid = self.pty.foreground_pgid();
        self.last_foreground_pid = Some(foreground_pid);
        connection.queue(RemoteMessage::HelloAck(HelloAck {
            protocol: diri_proto::remote_pty::ProtocolVersion::CURRENT,
            holder_build_id: BUILD_ID.to_string(),
            session_incarnation: self.state.session_incarnation.clone(),
            capabilities: {
                let mut capabilities = PHASE_ONE_CAPABILITIES.to_vec();
                if enhanced_keyboard
                    && hello.protocol.minor >= diri_proto::remote_pty::KITTY_KEYBOARD_PROTOCOL_MINOR
                    && self.screen.keyboard_enhancements_enabled()
                {
                    capabilities.push(diri_proto::remote_pty::RemoteCapability::KittyKeyboard);
                }
                capabilities
            },
            controller_epoch: epoch,
            process_state: self.state.process_state.clone(),
            child_identity: (hello.protocol.minor
                >= diri_proto::remote_pty::PROCESS_IDENTITY_PROTOCOL_MINOR)
                .then_some(self.state.child_identity)
                .flatten(),
            output_offset: self.state.output_offset,
            snapshot_sequence: self.state.snapshot_sequence,
            foreground_pid,
            grid_resume: grid_resume
                .as_ref()
                .map(|(base_sequence, grid)| match grid {
                    Ok(_) => GridResumeOutcome::Accepted {
                        base_sequence: *base_sequence,
                    },
                    Err(reason) => GridResumeOutcome::Declined { reason: *reason },
                }),
        }))?;
        self.queue_replay(connection, hello.last_acknowledged_output_offset)?;
        self.state.snapshot_sequence = self.state.snapshot_sequence.saturating_add(1);
        if let Some((_, Ok(grid))) = grid_resume {
            // Only the rows the controller does not already show. Its InputModes
            // travel with this delta; no reset boundary precedes it, because
            // an accepted resume means the generation is unchanged.
            connection.queue(RemoteMessage::GridDelta(GridDelta {
                sequence: self.state.snapshot_sequence,
                alt_screen: self.screen.is_alt_screen(),
                bracketed_paste: self.screen.bracketed_paste(),
                mouse: self.screen.mouse_modes(),
                grid,
            }))?;
        } else {
            self.queue_snapshot(connection)?;
        }
        connection.queue(RemoteMessage::ControlGranted(ControlGranted {
            controller_epoch: epoch,
        }))?;
        self.submit_checkpoint();
        Ok(())
    }

    /// The rows a resuming controller lacks, or why it must take a snapshot.
    /// Equal keyed digests mean the controller already shows that exact row,
    /// so the result reproduces the Holder's grid on the controller's side
    /// however many publications it missed. Nothing is retained between
    /// attaches: the request carries all the state the comparison needs.
    /// Applies a reset or a clear as one history-discarding boundary: parsed
    /// output is published first, then the screen changes, the reset
    /// generation and snapshot sequence advance and an authoritative
    /// `FullSnapshot` (preceded by its `TerminalResetState`) is queued. A clear
    /// reuses the reset boundary so the Engine drops in-flight scrollback
    /// reads and publishes a full grid exactly as it does after a reset.
    fn publish_screen_boundary(
        &mut self,
        connection: &mut Connection,
        boundary: ScreenBoundary,
    ) -> io::Result<()> {
        if connection.outbound.len() > MAX_OUTBOUND_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::WouldBlock,
                "reset output queue is full",
            ));
        }
        let generation = self
            .reset_generation
            .checked_add(1)
            .ok_or_else(|| io::Error::other("terminal reset generation exhausted"))?;
        let sequence = self
            .state
            .snapshot_sequence
            .checked_add(1)
            .ok_or_else(|| io::Error::other("terminal sequence exhausted"))?;
        // read_messages owns this connection outside self.connection.
        // Publish already parsed bytes before the boundary, never through
        // self.queue (which would see no current connection).
        if !self.pending_output.is_empty() {
            connection.queue(RemoteMessage::Terminal(Frame::output(
                self.pending_output_offset,
                &self.pending_output,
            )))?;
            self.pending_output.clear();
        }
        match boundary {
            ScreenBoundary::Reset => self.screen.reset(),
            ScreenBoundary::Clear => {
                self.screen.clear_scrollback();
            }
        }
        self.reset_generation = generation;
        self.reset_output_offset = self.state.output_offset;
        self.state.snapshot_sequence = sequence;
        self.dirty_since = None;
        self.repaint_hold = None;
        self.queue_snapshot(connection)
    }

    fn resume_grid(
        &self,
        request: &GridResume,
    ) -> Result<diri_proto::grid::GridUpdate, GridResumeDecline> {
        if request.controller_epoch == 0 || request.controller_epoch != self.state.controller_epoch
        {
            return Err(GridResumeDecline::StaleControllerEpoch);
        }
        if request.reset_generation != self.reset_generation {
            return Err(GridResumeDecline::ResetGenerationChanged);
        }
        let mut grid = self.screen.full_snapshot();
        let (Some(key), Some(digests)) = (request.key(), request.digests()) else {
            // Hello decoding already rejects malformed requests.
            return Err(GridResumeDecline::GeometryChanged);
        };
        if grid.cols != request.cols || grid.rows != request.rows {
            return Err(GridResumeDecline::GeometryChanged);
        }
        // Controllers at grid-resume-v1 negotiate annotations and inline
        // images, so these rows need no per-connection projection.
        let cols = grid.cols;
        grid.changed_rows.retain(|row| {
            digests.get(usize::from(row.y)).copied()
                != Some(diri_proto::remote_pty::grid_resume_row_digest(
                    &key,
                    cols,
                    &row.cells,
                    &row.metadata,
                ))
        });
        grid.is_full_snapshot = false;
        Ok(grid)
    }

    fn queue_replay(
        &self,
        connection: &mut Connection,
        acknowledged: Option<u64>,
    ) -> io::Result<()> {
        let tail = self.log.tail_offset();
        let requested = acknowledged.unwrap_or(tail);
        // A log that stopped accepting appends no longer reaches the live
        // offset; the snapshot that follows is the authoritative screen.
        if requested >= tail || self.degraded.log {
            return Ok(());
        }
        let start = requested.max(tail.saturating_sub(REPLAY_BUDGET_BYTES as u64));
        connection.queue(RemoteMessage::Terminal(Frame::replay_begin(start)))?;
        let mut offset = start;
        while offset < tail {
            let (actual, bytes) = self.log.read(offset, 64 * 1024)?;
            if bytes.is_empty() {
                break;
            }
            connection.queue(RemoteMessage::Terminal(Frame::output(actual, &bytes)))?;
            offset = actual + bytes.len() as u64;
        }
        connection.queue(RemoteMessage::Terminal(Frame::replay_end(tail)))
    }

    fn write_input(&mut self, bytes: &[u8]) -> io::Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        // Reading stops at the soft bound (see `input_backlogged`), so only
        // a peer flushing its socket on hangup can reach this one.
        if self.pending_input.len().saturating_add(bytes.len()) > MAX_BACKLOGGED_INPUT_BYTES {
            return Err(Recoverable::error(
                "input_queue_full",
                io::ErrorKind::WouldBlock,
                "pending input queue is full",
            ));
        }
        self.pending_input.push(bytes);
        // One publication can be trailing output already in flight and the
        // next the actual echo/TUI response. Keep the fast path bounded to
        // those two frames so a keystroke cannot unthrottle a bulk stream.
        self.interactive_grid_budget = INTERACTIVE_GRID_BUDGET;
        self.foreground_probe_deadline = Some(Instant::now() + FOREGROUND_PROBE_AFTER_INPUT);
        self.flush_input()
    }

    fn input_backlogged(&self) -> bool {
        self.pending_input.len() >= MAX_PENDING_INPUT_BYTES
    }

    fn flush_input(&mut self) -> io::Result<()> {
        while !self.pending_input.is_empty() {
            match self.pty_writer.write(self.pending_input.remaining()) {
                Ok(0) => {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "PTY input write returned zero",
                    ));
                }
                Ok(count) => self.pending_input.consume(count),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    fn flush_connection(&mut self) -> io::Result<()> {
        let Some(connection) = self.connection.as_mut() else {
            return Ok(());
        };
        match connection.flush() {
            Ok(()) => Ok(()),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
                ) =>
            {
                self.connection = None;
                Ok(())
            }
            Err(error) => Err(error),
        }
    }

    fn poll_timeout_ms(&self) -> libc::c_int {
        let grid = self.grid_due().map(poll_timeout);
        let probe = self.foreground_probe_deadline.map(poll_timeout);
        let stop = self
            .stop
            .as_ref()
            .and_then(|stop| stop.grace_deadline.or(stop.flush_deadline))
            .map(poll_timeout);
        let accept = self.degraded.accept_paused_until.map(poll_timeout);
        [grid, probe, stop, accept]
            .into_iter()
            .flatten()
            .min()
            .unwrap_or(-1)
    }

    fn emit_foreground_process(&mut self) -> io::Result<()> {
        if self.controller_protocol_minor < FOREGROUND_PROCESS_PROTOCOL_MINOR {
            self.foreground_probe_deadline = None;
            return Ok(());
        }
        if self
            .connection
            .as_ref()
            .is_none_or(|connection| connection.epoch.is_none())
        {
            // No controller consumes these samples. An expired deadline must
            // not keep poll(0) spinning after EOF, release, or a failed write.
            self.foreground_probe_deadline = None;
            return Ok(());
        }
        let pid = self.pty.foreground_pgid();
        if self.last_foreground_pid != Some(pid) {
            self.last_foreground_pid = Some(pid);
            self.queue(RemoteMessage::ForegroundProcess(ForegroundProcess { pid }))?;
        }
        let child_pid = match self.state.process_state {
            RemoteProcessState::Running { pid } => pid as i32,
            RemoteProcessState::Exited { .. } => {
                self.foreground_probe_deadline = None;
                return Ok(());
            }
        };
        let running = pid.is_some_and(|pgid| pgid != child_pid);
        if running {
            self.foreground_probe_deadline = Some(Instant::now() + FOREGROUND_PROBE_WHILE_JOB);
        } else if self
            .foreground_probe_deadline
            .is_some_and(|deadline| deadline <= Instant::now())
        {
            self.foreground_probe_deadline = None;
        }
        Ok(())
    }

    /// When the pending grid diff is due, if one is pending, without a
    /// keystroke's fast path: a destructive repaint's hold, the coalescing
    /// interval, or the leading edge.
    fn grid_due(&self) -> Option<Instant> {
        self.dirty_since.map(|since| {
            if let Some(hold) = self.repaint_hold {
                // A destructive repaint waits for its redraw (or the hold).
                return hold;
            }
            if self.screen.filled_cells() < self.published_filled
                && !self.screen.lost_cells_only_on_cursor_row()
            {
                // Content was removed and may be about to be redrawn: give
                // the redraw the whole interval, as before the leading edge.
                // A line edit on the cursor's row (backspace, a progress
                // line rewritten shorter) has no redraw coming, so it goes
                // out on the leading edge like output that adds, as the
                // local Engine pump does.
                return since + DIFF_COALESCE;
            }
            grid_due(
                since,
                self.last_output.unwrap_or(since),
                self.last_grid_publication,
            )
        })
    }

    fn emit_grid_delta(&mut self) -> io::Result<()> {
        self.interactive_grid_budget = self.interactive_grid_budget.saturating_sub(1);
        self.dirty_since = None;
        self.last_grid_publication = Some(Instant::now());
        self.published_filled = self.screen.filled_cells();
        self.screen.mark_row_baseline();
        self.repaint_hold = None;
        if self
            .connection
            .as_ref()
            .is_none_or(|connection| connection.epoch.is_none())
        {
            return Ok(());
        }
        let grid = self.screen.grid_update(false);
        self.state.snapshot_sequence = self.state.snapshot_sequence.saturating_add(1);
        if grid.is_full_snapshot {
            self.queue(RemoteMessage::FullSnapshot(FullSnapshot {
                sequence: self.state.snapshot_sequence,
                alt_screen: self.screen.is_alt_screen(),
                bracketed_paste: self.screen.bracketed_paste(),
                mouse: self.screen.mouse_modes(),
                grid,
            }))?;
        } else {
            self.queue(RemoteMessage::GridDelta(GridDelta {
                sequence: self.state.snapshot_sequence,
                alt_screen: self.screen.is_alt_screen(),
                bracketed_paste: self.screen.bracketed_paste(),
                mouse: self.screen.mouse_modes(),
                grid,
            }))?;
        }
        Ok(())
    }

    fn queue(&mut self, message: RemoteMessage) -> io::Result<()> {
        let Some(mut connection) = self.connection.take() else {
            return Ok(());
        };
        connection.keyboard = self.screen.input_keyboard_state();
        connection.reset_state = Some(diri_proto::remote_pty::TerminalResetState {
            incarnation: self.state.session_incarnation.clone(),
            generation: self.reset_generation,
            sequence: self.state.snapshot_sequence,
            output_offset: self.reset_output_offset,
        });
        if ensure_keyboard_controller(connection.keyboard, connection.enhanced_keyboard).is_err() {
            // An output mode change invalidates only this controller. The
            // Holder and Agent continue, and a capable client can reseed.
            connection.send_fatal(
                "enhanced_keyboard_required",
                "active enhanced keyboard modes require enhanced-keyboard-v1",
            );
            return Ok(());
        }
        connection.queue(message)?;
        if connection.outbound.len() > MAX_OUTBOUND_BYTES {
            if connection.sent != 0 {
                // Bytes from the head frame already reached the client; a
                // same-stream reseed would begin in the middle of that frame.
                // Drop only this Bridge. Engine reconnects by sequence and
                // receives an authoritative FullSnapshot.
                return Ok(());
            }
            connection.outbound.clear();
            connection.sent = 0;
            connection.queue_error(
                "slow_client_reseed",
                "incremental output was discarded; applying a fresh terminal snapshot",
                false,
            )?;
            self.state.snapshot_sequence = self.state.snapshot_sequence.saturating_add(1);
            self.queue_snapshot(&mut connection)?;
        }
        self.connection = Some(connection);
        Ok(())
    }

    fn queue_snapshot(&self, connection: &mut Connection) -> io::Result<()> {
        connection.keyboard = self.screen.input_keyboard_state();
        connection.reset_state = Some(diri_proto::remote_pty::TerminalResetState {
            incarnation: self.state.session_incarnation.clone(),
            generation: self.reset_generation,
            sequence: self.state.snapshot_sequence,
            output_offset: self.reset_output_offset,
        });
        connection.queue(RemoteMessage::FullSnapshot(FullSnapshot {
            sequence: self.state.snapshot_sequence,
            alt_screen: self.screen.is_alt_screen(),
            bracketed_paste: self.screen.bracketed_paste(),
            mouse: self.screen.mouse_modes(),
            grid: self.screen.full_snapshot(),
        }))
    }

    fn record_exit(&mut self) -> io::Result<()> {
        // Close and join the independent guard before reaping the session
        // leader. This lets it kill any surviving grandchildren while the
        // process-group id is still protected from PID reuse by the zombie.
        self.process_guard.finish()?;
        let exit = self.pty.wait()?;
        self.exit_watcher = None;
        self.pending_exit = Some(exit);
        Ok(())
    }

    fn finish_exit(&mut self, exit: Exit) -> io::Result<()> {
        // The leader is reaped, but every PTY tail byte must precede ProcessExit.
        self.flush_output()?;
        if self.dirty_since.is_some() {
            self.emit_grid_delta()?;
        }
        let (state, message) = match exit {
            Exit::Code(code) => (
                RemoteProcessState::Exited {
                    code: Some(code),
                    signal: None,
                },
                ProcessExit {
                    code: Some(code),
                    signal: None,
                },
            ),
            Exit::Signal(signal) => (
                RemoteProcessState::Exited {
                    code: None,
                    signal: Some(signal),
                },
                ProcessExit {
                    code: None,
                    signal: Some(signal),
                },
            ),
        };
        self.state.process_state = state;
        if !self.degraded.log
            && let Err(error) = self.log.flush()
        {
            holder_diagnostic_line(format_args!("output log flush failed at exit: {error}"));
            self.degraded.log = true;
        }
        self.persist_exit_state();
        self.queue(RemoteMessage::ProcessExit(message))
    }
}

/// Return true only at EOF; a yield retains the reader for the next poll turn.
fn drain_ready(
    reader: &mut impl Read,
    mut consume: impl FnMut(&[u8]) -> io::Result<()>,
) -> io::Result<bool> {
    let mut buffer = [0_u8; 64 * 1024];
    let started = Instant::now();
    let mut remaining = 64 * 1024;
    while remaining > 0 && started.elapsed() < Duration::from_millis(2) {
        let capacity = buffer.len().min(remaining);
        match reader.read(&mut buffer[..capacity]) {
            Ok(0) => return Ok(true),
            Ok(count) => {
                remaining -= count;
                consume(&buffer[..count])?;
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(false),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    Ok(false)
}

#[cfg(test)]
mod fairness_tests {
    use super::*;
    #[test]
    fn continuously_readable_output_yields_to_input() {
        // A PTY producer that never reaches WouldBlock: the old owner loop
        // spends the entire burst here before servicing controller input.
        let mut source = io::repeat(b'x').take(64 * 1024 * 128);
        let mut consumed = 0;
        let started = Instant::now();
        let eof = drain_ready(&mut source, |bytes| {
            consumed += bytes.len();
            std::thread::sleep(Duration::from_millis(1));
            Ok(())
        })
        .unwrap();
        eprintln!(
            "continuous output owner turn: {:?}, {consumed} bytes",
            started.elapsed()
        );
        assert!(
            started.elapsed() < Duration::from_millis(40),
            "output starved controller service"
        );
        assert!(!eof);
        assert!(consumed > 0);
        // A yield must retain every remaining byte for subsequent turns.
        while !drain_ready(&mut source, |bytes| {
            consumed += bytes.len();
            Ok(())
        })
        .unwrap()
        {}
        assert_eq!(consumed, 64 * 1024 * 128);
    }
}

fn resolve_remote_executable(
    argv: &[String],
    environment: &[diri_proto::remote_pty::EnvironmentVariable],
) -> io::Result<Vec<String>> {
    let mut resolved = argv.to_vec();
    let executable = resolved
        .first_mut()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "argv is empty"))?;
    if executable.contains('/') {
        return Ok(resolved);
    }
    let path = environment
        .iter()
        .rev()
        .find(|variable| variable.name == "PATH")
        .map(|variable| variable.value.as_str())
        .unwrap_or("/usr/local/bin:/usr/bin:/bin");
    for directory in path.split(':').filter(|directory| !directory.is_empty()) {
        let candidate = std::path::Path::new(directory).join(&*executable);
        if let Ok(metadata) = fs::metadata(&candidate)
            && metadata.is_file()
            && metadata.permissions().mode() & 0o111 != 0
        {
            *executable = candidate.to_string_lossy().into_owned();
            return Ok(resolved);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "Agent executable was not found on the captured remote PATH",
    ))
}

/// A controller request that failed without harming the session: answered
/// with a non-fatal structured error, and the connection keeps being served.
/// Anything else a controller sends wrong still closes its connection fatally.
#[derive(Debug)]
struct Recoverable {
    code: &'static str,
    message: String,
}

impl Recoverable {
    fn error(code: &'static str, kind: io::ErrorKind, message: &str) -> io::Error {
        io::Error::new(
            kind,
            Self {
                code,
                message: message.to_string(),
            },
        )
    }

    fn of(error: &io::Error) -> Option<&Self> {
        error.get_ref()?.downcast_ref::<Self>()
    }
}

impl std::fmt::Display for Recoverable {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for Recoverable {}

/// Whether the controller's socket reports hangup or error, which `poll`
/// raises whether or not reading was asked for.
fn peer_hung_up(connection: &Connection) -> bool {
    let mut descriptor = libc::pollfd {
        fd: connection.stream.as_raw_fd(),
        events: 0,
        revents: 0,
    };
    // SAFETY: one initialized pollfd for the call's duration; zero timeout.
    let ready = unsafe { libc::poll(&mut descriptor, 1, 0) };
    ready > 0 && descriptor.revents & (libc::POLLHUP | libc::POLLERR) != 0
}

fn ensure_keyboard_controller(
    keyboard: Option<diri_proto::terminal_input::KeyboardState>,
    capable: bool,
) -> io::Result<()> {
    if keyboard.is_none_or(|state| state.requires_enhanced_controller()) && !capable {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "active enhanced keyboard modes require enhanced-keyboard-v1",
        ));
    }
    Ok(())
}

/// The Holder's emulator. It places inline images (the shared Kitty/iTerm2
/// interception) and, from `query-replies-v1`, answers every query its
/// program makes from its own state, as the local Engine's screen does:
/// cursor position, status, device attributes, mode and size reports,
/// XTVERSION, XTGETTCAP, DECRQSS, image probes and `OSC 7501` support, and
/// color queries from the palette its controller pushed. Before
/// `inline-images-v1` this terminal answered nothing, and before
/// `query-replies-v1` only image probes.
///
/// With `keyboard_enhancements` (`kitty-keyboard-v1`: the launching Engine
/// encodes negotiated flags) the program may also negotiate kitty keyboard
/// flags: `CSI ? u` is answered and push/pop/set change the flags the
/// controller receives in `InputModes`. Without it the parser keeps kitty
/// negotiation disabled, exactly as every earlier Holder.
fn holder_screen(cols: u16, rows: u16, keyboard_enhancements: bool) -> HeadlessScreen {
    let (cols, rows) = (usize::from(cols), usize::from(rows));
    if keyboard_enhancements {
        HeadlessScreen::new_with_keyboard_enhancements(cols, rows)
    } else {
        HeadlessScreen::new(cols, rows)
    }
    .with_inline_images()
    .answering_program_status_queries()
    .with_host_replies(terminal_version())
}

/// What XTVERSION reports: the terminal and this Helper's build.
fn terminal_version() -> String {
    format!("diri {}", &BUILD_ID[..BUILD_ID.len().min(12)])
}

/// Removes every occurrence of `needle` from `bytes`. Replies are a few
/// bytes per query, so a plain scan suffices.
fn remove_all(bytes: &mut Vec<u8>, needle: &[u8]) {
    let mut kept = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index..].starts_with(needle) {
            index += needle.len();
        } else {
            kept.push(bytes[index]);
            index += 1;
        }
    }
    *bytes = kept;
}

/// `ws_xpixel`/`ws_ypixel` at the cell size images are placed with.
fn text_area_pixels(cols: u16, rows: u16) -> (u16, u16) {
    let (width, height) = diri_terminal_state::DEFAULT_CELL_PIXELS;
    (cols.saturating_mul(width), rows.saturating_mul(height))
}

fn strip_image_anchors(metadata: &mut diri_proto::grid::RowMetadata) {
    metadata
        .links
        .retain(|link| !diri_proto::inline_image::is_anchor(&link.uri));
}

#[derive(Clone, Copy)]
enum ScreenBoundary {
    Reset,
    Clear,
}

struct Connection {
    enhanced_keyboard: bool,
    terminal_reset: bool,
    /// `terminal-clear-v1`, only ever alongside `terminal_reset`.
    terminal_clear: bool,
    terminal_styles: bool,
    /// The controller asked for `grid-history-v1`.
    grid_history: bool,
    /// The controller speaks `inline-images-v1`: it may read images, and
    /// image anchors in the grid are meaningful to it.
    inline_images: bool,
    /// The controller speaks `query-replies-v1`: it leaves every reply to
    /// this Holder, `OSC 7501` support queries included.
    query_replies: bool,
    reset_state: Option<diri_proto::remote_pty::TerminalResetState>,
    protocol_minor: u16,
    keyboard: Option<diri_proto::terminal_input::KeyboardState>,
    stream: UnixStream,
    codec: RemoteCodec,
    epoch: Option<u64>,
    outbound: Vec<u8>,
    sent: usize,
}

impl Connection {
    fn new(stream: UnixStream) -> Self {
        Self {
            enhanced_keyboard: false,
            terminal_reset: false,
            terminal_clear: false,
            terminal_styles: false,
            grid_history: false,
            inline_images: false,
            query_replies: false,
            reset_state: None,
            protocol_minor: 0,
            keyboard: Some(Default::default()),
            stream,
            codec: RemoteCodec::new(),
            epoch: None,
            outbound: Vec::with_capacity(64 * 1024),
            sent: 0,
        }
    }

    fn queue(&mut self, mut message: RemoteMessage) -> io::Result<()> {
        if self.protocol_minor < diri_proto::remote_pty::TERMINAL_ANNOTATIONS_PROTOCOL_MINOR {
            match &mut message {
                RemoteMessage::HelloAck(value) => value.capabilities.retain(|capability| {
                    *capability != diri_proto::remote_pty::RemoteCapability::TerminalAnnotations
                }),
                RemoteMessage::FullSnapshot(value) => {
                    for row in &mut value.grid.changed_rows {
                        row.metadata = Default::default();
                    }
                }
                RemoteMessage::GridDelta(value) => {
                    for row in &mut value.grid.changed_rows {
                        row.metadata = Default::default();
                    }
                }
                RemoteMessage::ScrollbackResponse(value) => value.result.metadata.clear(),
                _ => {}
            }
        }
        if !self.grid_history {
            match &mut message {
                RemoteMessage::HelloAck(value) => value.capabilities.retain(|capability| {
                    *capability != diri_proto::remote_pty::RemoteCapability::GridHistory
                }),
                RemoteMessage::FullSnapshot(value) => value.grid.history = None,
                RemoteMessage::GridDelta(value) => value.grid.history = None,
                _ => {}
            }
        }
        if !self.terminal_styles {
            // An older controller rejects unknown annotation fields; it gets
            // the plain underline bit and the default cursor it always drew.
            match &mut message {
                RemoteMessage::HelloAck(value) => value.capabilities.retain(|capability| {
                    *capability != diri_proto::remote_pty::RemoteCapability::TerminalStyles
                }),
                RemoteMessage::FullSnapshot(value) => value.grid.strip_styles(),
                RemoteMessage::GridDelta(value) => value.grid.strip_styles(),
                RemoteMessage::ScrollbackResponse(value) => value
                    .result
                    .metadata
                    .iter_mut()
                    .for_each(|metadata| metadata.styles.clear()),
                _ => {}
            }
        }
        if self.protocol_minor < diri_proto::remote_pty::INPUT_MODES_PROTOCOL_MINOR
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::InputModes
            });
        }
        if !self.enhanced_keyboard
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::EnhancedKeyboard
            });
        }
        if !self.inline_images {
            match &mut message {
                RemoteMessage::HelloAck(value) => value.capabilities.retain(|capability| {
                    *capability != diri_proto::remote_pty::RemoteCapability::InlineImages
                }),
                // A controller that cannot read pixels gets plain blanks, not
                // links it cannot resolve.
                RemoteMessage::FullSnapshot(value) => {
                    for row in &mut value.grid.changed_rows {
                        strip_image_anchors(&mut row.metadata);
                    }
                }
                RemoteMessage::GridDelta(value) => {
                    for row in &mut value.grid.changed_rows {
                        strip_image_anchors(&mut row.metadata);
                    }
                }
                RemoteMessage::ScrollbackResponse(value) => {
                    value
                        .result
                        .metadata
                        .iter_mut()
                        .for_each(strip_image_anchors);
                }
                _ => {}
            }
        }
        if self.protocol_minor < GRID_RESUME_PROTOCOL_MINOR
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::GridResume
            });
        }
        if !self.query_replies
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::QueryReplies
            });
        }
        if !self.terminal_reset
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::TerminalReset
            });
        }
        if !self.terminal_clear
            && let RemoteMessage::HelloAck(value) = &mut message
        {
            value.capabilities.retain(|capability| {
                *capability != diri_proto::remote_pty::RemoteCapability::TerminalClear
            });
        }
        if matches!(
            &message,
            RemoteMessage::FullSnapshot(_) | RemoteMessage::GridDelta(_)
        ) {
            ensure_keyboard_controller(self.keyboard, self.enhanced_keyboard)?;
        }
        // Mode state and its grid are admitted as one publication. The Holder's
        // overflow/reseed decision must never run between these two frames.
        let start = self.outbound.len();
        let result = (|| {
            if self.terminal_reset
                && let RemoteMessage::FullSnapshot(snapshot) = &message
            {
                let mut reset = self.reset_state.clone().ok_or_else(|| {
                    diri_proto::remote_pty::RemoteCodecError::InvalidFullSnapshot(
                        "reset boundary is unavailable".into(),
                    )
                })?;
                reset.sequence = snapshot.sequence;
                RemoteCodec::encode_into(
                    &RemoteMessage::TerminalResetState(reset),
                    &mut self.outbound,
                )?;
            }
            if self.protocol_minor >= diri_proto::remote_pty::INPUT_MODES_PROTOCOL_MINOR {
                let sequence = match &message {
                    RemoteMessage::FullSnapshot(value) => Some(value.sequence),
                    RemoteMessage::GridDelta(value) => Some(value.sequence),
                    _ => None,
                };
                if let Some(sequence) = sequence {
                    RemoteCodec::encode_into(
                        &RemoteMessage::InputModes(diri_proto::remote_pty::InputModes {
                            sequence,
                            keyboard: if self.enhanced_keyboard {
                                self.keyboard
                            } else {
                                self.keyboard.map(|state| state.legacy_projection())
                            },
                        }),
                        &mut self.outbound,
                    )?;
                }
            }
            RemoteCodec::encode_into(&message, &mut self.outbound)
        })();
        if result.is_err() {
            self.outbound.truncate(start);
        }
        result.map_err(io::Error::other)
    }

    fn queue_error(&mut self, code: &str, message: &str, fatal: bool) -> io::Result<()> {
        self.queue(RemoteMessage::Error(RemoteError {
            code: code.to_string(),
            message: message.to_string(),
            fatal,
        }))
    }

    fn send_fatal(&mut self, code: &str, message: &str) {
        // Handshake failures must reach the Bridge as structured errors. A
        // bounded blocking write is safe here because this connection is
        // immediately discarded and the PTY event loop cannot wait forever.
        self.outbound.clear();
        self.sent = 0;
        if self.queue_error(code, message, true).is_err() {
            return;
        }
        let _ = self.stream.set_nonblocking(false);
        let _ = self
            .stream
            .set_write_timeout(Some(Duration::from_millis(100)));
        let _ = self.stream.write_all(&self.outbound);
        let _ = self.stream.flush();
    }

    fn flush(&mut self) -> io::Result<()> {
        while self.sent < self.outbound.len() {
            match self.stream.write(&self.outbound[self.sent..]) {
                Ok(0) => {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "attach write returned zero",
                    ));
                }
                Ok(count) => self.sent += count,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        self.outbound.clear();
        self.sent = 0;
        Ok(())
    }
}

#[derive(Default)]
struct PendingBytes {
    bytes: Vec<u8>,
    consumed: usize,
}

impl PendingBytes {
    fn push(&mut self, bytes: &[u8]) {
        if self.consumed == self.bytes.len() {
            self.bytes.clear();
            self.consumed = 0;
        }
        self.bytes.extend_from_slice(bytes);
    }

    fn consume(&mut self, count: usize) {
        self.consumed += count;
        if self.consumed == self.bytes.len() {
            self.bytes.clear();
            self.consumed = 0;
        }
    }

    fn remaining(&self) -> &[u8] {
        &self.bytes[self.consumed..]
    }

    fn len(&self) -> usize {
        self.bytes.len().saturating_sub(self.consumed)
    }

    fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

pub fn read_limited_json<R: Read, T: serde::de::DeserializeOwned>(
    reader: R,
    maximum: usize,
) -> io::Result<T> {
    let mut bytes = Vec::new();
    reader.take(maximum as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > maximum {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "JSON request exceeds its size limit",
        ));
    }
    serde_json::from_slice(&bytes)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))
}

fn allowed_signal(signal: i32) -> bool {
    matches!(
        signal,
        libc::SIGINT
            | libc::SIGTERM
            | libc::SIGKILL
            | libc::SIGSTOP
            | libc::SIGCONT
            | libc::SIGHUP
            | libc::SIGQUIT
    )
}

/// When a pending grid diff is due: once the PTY has been quiet for
/// [`OUTPUT_QUIET`], provided the last diff is at least [`DIFF_COALESCE`]
/// old, and never later than [`DIFF_COALESCE`] after the batch opened.
///
/// Output after a pause is published on its leading edge; output that never
/// pauses for the quiet window is still published at most once per
/// interval, so a stream cannot exceed one diff per [`DIFF_COALESCE`].
fn grid_due(
    dirty_since: Instant,
    last_output: Instant,
    last_published: Option<Instant>,
) -> Instant {
    let ceiling = dirty_since + DIFF_COALESCE;
    let cadence = last_published.map_or(dirty_since, |at| at + DIFF_COALESCE);
    ceiling.min(cadence.max(last_output + OUTPUT_QUIET))
}

/// Milliseconds until `deadline`, rounded up: poll(2) takes whole
/// milliseconds, and rounding down would spin poll(0) through the last
/// fraction of every wait (all of a sub-millisecond quiet window).
fn poll_timeout(deadline: Instant) -> libc::c_int {
    let now = Instant::now();
    if deadline <= now {
        return 0;
    }
    deadline
        .duration_since(now)
        .as_micros()
        .div_ceil(1_000)
        .min(libc::c_int::MAX as u128) as libc::c_int
}

/// A valid Resize immediately followed by another in the same read: applying
/// it would resize the PTY, reflow and publish a size the terminal leaves at
/// once, as the Engine's attach reader also skips. Only adjacent Resizes
/// supersede one another, so input and mouse frames keep their order; a
/// malformed Resize is still handled, and rejected.
fn resize_superseded(message: &RemoteMessage, next: Option<&RemoteMessage>) -> bool {
    let (RemoteMessage::Terminal(frame), Some(RemoteMessage::Terminal(next))) = (message, next)
    else {
        return false;
    };
    frame.frame_type == FrameType::Resize
        && next.frame_type == FrameType::Resize
        && frame.payload.len() == 4
        && frame
            .resize_payload()
            .is_some_and(|(cols, rows)| validate_terminal_dimensions(cols, rows).is_ok())
}

fn terminate_process_group(pid: u32) {
    if let Ok(pid) = libc::pid_t::try_from(pid) {
        // SAFETY: the hidden Holder called `setsid`, so its pid is also its
        // process-group id. Errors are deliberately ignored on cleanup.
        unsafe {
            libc::kill(-pid, libc::SIGKILL);
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn enhanced_modes_require_explicit_opt_in_and_legacy_payload_is_exact() {
        let screen = HeadlessScreen::new(4, 2);
        let snapshot = || {
            RemoteMessage::FullSnapshot(FullSnapshot {
                sequence: 7,
                alt_screen: false,
                bracketed_paste: false,
                mouse: Default::default(),
                grid: screen.full_snapshot(),
            })
        };
        for capable in [false, true] {
            for flags in 0..32 {
                let (stream, _peer) = UnixStream::pair().unwrap();
                let mut connection = Connection::new(stream);
                connection.protocol_minor =
                    diri_proto::remote_pty::ENHANCED_KEYBOARD_PROTOCOL_MINOR;
                connection.enhanced_keyboard = capable;
                connection.keyboard.as_mut().unwrap().enhancements =
                    Some(flags.try_into().unwrap());
                let result = connection.queue(snapshot());
                if !capable && flags != 0 {
                    assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Unsupported);
                    assert!(connection.outbound.is_empty());
                    continue;
                }
                result.unwrap();
                let messages = RemoteCodec::new().feed(&connection.outbound).unwrap();
                let RemoteMessage::InputModes(modes) = &messages[0] else {
                    panic!("mode prefix")
                };
                let json = serde_json::to_value(modes).unwrap();
                if capable {
                    assert_eq!(modes.keyboard.unwrap().enhancements.unwrap().bits(), flags);
                } else {
                    assert_eq!(
                        json,
                        serde_json::json!({"sequence":7,"keyboard":{"applicationCursorKeys":false,"applicationKeypad":false}})
                    );
                }
            }
        }
    }

    #[test]
    fn input_modes_and_grid_are_one_negotiated_publication() {
        use diri_proto::terminal_input::KeyboardState;
        for minor in [8, 9] {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            connection.protocol_minor = minor;
            connection.keyboard = Some(KeyboardState {
                enhancements: None,
                application_cursor_keys: true,
                application_keypad: true,
            });
            let screen = diri_terminal_state::HeadlessScreen::new(4, 2);
            let snapshot = FullSnapshot {
                sequence: 42,
                alt_screen: false,
                bracketed_paste: false,
                mouse: Default::default(),
                grid: screen.full_snapshot(),
            };
            connection
                .queue(RemoteMessage::FullSnapshot(snapshot))
                .unwrap();
            let frames = RemoteCodec::new().feed(&connection.outbound).unwrap();
            assert_eq!(frames.len(), if minor == 9 { 2 } else { 1 });
            if minor == 9 {
                assert!(
                    matches!(&frames[0], RemoteMessage::InputModes(state) if state.sequence == 42 && state.keyboard == connection.keyboard)
                );
            }
            assert!(
                matches!(frames.last(), Some(RemoteMessage::FullSnapshot(state)) if state.sequence == 42)
            );
            let before = connection.outbound.clone();
            let mut invalid = screen.full_snapshot();
            invalid.cols = 0;
            assert!(
                connection
                    .queue(RemoteMessage::FullSnapshot(FullSnapshot {
                        sequence: 43,
                        alt_screen: false,
                        bracketed_paste: false,
                        mouse: Default::default(),
                        grid: invalid
                    }))
                    .is_err()
            );
            assert_eq!(
                connection.outbound, before,
                "failed grid must roll back its mode prefix"
            );
        }
    }

    use super::*;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn output_after_quiet_is_due_after_the_quiet_window_only() {
        let start = Instant::now();
        // Nothing published yet, or long enough ago: due once the PTY has
        // been silent for OUTPUT_QUIET (was the whole interval).
        assert_eq!(grid_due(start, start, None), start + OUTPUT_QUIET);
        assert_eq!(
            grid_due(start + 500 * MS, start + 500 * MS, Some(start)),
            start + 500 * MS + OUTPUT_QUIET
        );
        assert_eq!(
            grid_due(start + DIFF_COALESCE, start + DIFF_COALESCE, Some(start)),
            start + DIFF_COALESCE + OUTPUT_QUIET
        );
        // More output inside the window moves it along.
        assert_eq!(
            grid_due(start, start + 600 * Duration::from_micros(1), None),
            start + 1_600 * Duration::from_micros(1)
        );
    }

    #[test]
    fn continuous_output_stays_paced_by_the_interval() {
        let start = Instant::now();
        // A batch that opened 1 ms after the last diff waits for the cadence,
        // even once the PTY goes quiet.
        assert_eq!(
            grid_due(start + MS, start + MS, Some(start)),
            start + DIFF_COALESCE
        );
        // Output that never pauses is due at the batch's ceiling, never later.
        assert_eq!(
            grid_due(start + MS, start + 30 * MS, Some(start)),
            start + MS + DIFF_COALESCE
        );
        assert_eq!(
            grid_due(start, start + 30 * MS, None),
            start + DIFF_COALESCE
        );
        // Whatever the inputs, consecutive diffs are at least one interval
        // apart unless the batch itself reached its ceiling, which can only
        // open after the previous diff.
        for opened in 0..20 {
            for quiet in 0..40 {
                let opened = start + opened * MS / 2;
                let due = grid_due(opened, opened + quiet * MS / 4, Some(start));
                assert!(due >= start + DIFF_COALESCE || due == opened + DIFF_COALESCE);
                assert!(due <= opened + DIFF_COALESCE);
            }
        }
    }

    #[test]
    fn poll_timeouts_round_up_instead_of_spinning() {
        let deadline = Instant::now() + 300 * Duration::from_micros(1);
        assert_eq!(poll_timeout(deadline), 1);
        assert_eq!(poll_timeout(Instant::now() - MS), 0);
        assert!(OUTPUT_QUIET * 4 <= DIFF_COALESCE);
    }

    #[test]
    fn only_a_valid_resize_followed_by_a_resize_is_superseded() {
        let resize = |cols, rows| RemoteMessage::Terminal(Frame::resize(cols, rows));
        let input = RemoteMessage::Terminal(Frame::input(b"x".to_vec()));
        assert!(resize_superseded(&resize(100, 30), Some(&resize(101, 30))));
        assert!(!resize_superseded(&resize(100, 30), None));
        assert!(!resize_superseded(&resize(100, 30), Some(&input)));
        assert!(!resize_superseded(&input, Some(&resize(100, 30))));
        // A malformed Resize is handled, so the controller hears about it.
        assert!(!resize_superseded(&resize(0, 30), Some(&resize(100, 30))));
        let mut short = Frame::resize(100, 30);
        short.payload.truncate(3);
        assert!(!resize_superseded(
            &RemoteMessage::Terminal(short),
            Some(&resize(100, 30))
        ));
        // Only the last of a burst is applied, and input keeps its place.
        let burst = [
            resize(100, 30),
            resize(101, 30),
            input.clone(),
            resize(102, 30),
            resize(103, 31),
        ];
        let mut kept = Vec::new();
        let mut messages = burst.iter().peekable();
        while let Some(message) = messages.next() {
            if !resize_superseded(message, messages.peek().copied()) {
                kept.push(message);
            }
        }
        assert_eq!(kept, [&burst[1], &input, &burst[4]]);
    }

    #[test]
    fn annotations_are_negotiated_without_breaking_old_controllers() {
        use diri_proto::grid::{ChangedRow, GridCell, GridUpdate, LinkSpan};
        for minor in [5, 6] {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            connection.protocol_minor = minor;
            let mut row = ChangedRow::new(0, vec![GridCell::default(); 4]);
            row.metadata.links.push(LinkSpan {
                start: 0,
                end: 4,
                uri: "https://example.com".into(),
            });
            let mut grid = GridUpdate {
                cols: 4,
                rows: 1,
                cursor_col: 0,
                cursor_row: 0,
                cursor_visible: true,
                is_full_snapshot: true,
                changed_rows: Vec::new(),
                cursor_style: Default::default(),
                history: None,
            };
            grid.is_full_snapshot = true;
            grid.changed_rows.push(row);
            connection
                .queue(RemoteMessage::FullSnapshot(FullSnapshot {
                    sequence: 1,
                    alt_screen: false,
                    bracketed_paste: false,
                    mouse: Default::default(),
                    grid,
                }))
                .unwrap();
            let messages = RemoteCodec::new().feed(&connection.outbound).unwrap();
            let RemoteMessage::FullSnapshot(snapshot) = &messages[0] else {
                panic!("snapshot");
            };
            assert_eq!(
                snapshot.grid.changed_rows[0].metadata.links.len(),
                usize::from(minor >= 6)
            );
        }
        assert_eq!(
            serde_json::to_string(&diri_proto::remote_pty::RemoteCapability::TerminalAnnotations)
                .unwrap(),
            "\"terminal-annotations-v1\""
        );
    }

    #[test]
    fn styles_are_negotiated_without_breaking_old_controllers() {
        use diri_proto::grid::{
            ChangedRow, CursorShape, CursorStyle, GridCell, GridUpdate, StyleSpan, UnderlineKind,
        };
        // A current-minor controller that did not ask gets the legacy grid.
        for (minor, requested) in [(16, false), (18, false), (18, true)] {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            connection.protocol_minor = minor;
            connection.terminal_styles = requested;
            let mut row = ChangedRow::new(0, vec![GridCell::default(); 4]);
            row.metadata.styles.push(StyleSpan {
                start: 0,
                end: 4,
                underline: UnderlineKind::Curly,
                underline_color: None,
                overline: false,
            });
            let grid = GridUpdate {
                cols: 4,
                rows: 1,
                cursor_col: 0,
                cursor_row: 0,
                cursor_visible: true,
                is_full_snapshot: true,
                changed_rows: vec![row],
                cursor_style: CursorStyle {
                    shape: CursorShape::Bar,
                    steady: true,
                },
                history: None,
            };
            connection
                .queue(RemoteMessage::FullSnapshot(FullSnapshot {
                    sequence: 1,
                    alt_screen: false,
                    bracketed_paste: false,
                    mouse: Default::default(),
                    grid,
                }))
                .unwrap();
            let messages = RemoteCodec::new().feed(&connection.outbound).unwrap();
            // A controller with input modes gets its mode state first.
            let Some(snapshot) = messages.iter().find_map(|message| match message {
                RemoteMessage::FullSnapshot(snapshot) => Some(snapshot),
                _ => None,
            }) else {
                panic!("snapshot");
            };
            let capable = requested;
            assert_eq!(
                snapshot.grid.changed_rows[0].metadata.styles.len(),
                usize::from(capable)
            );
            assert_eq!(
                snapshot.grid.cursor_style.shape == CursorShape::Bar,
                capable
            );
        }
    }

    #[test]
    fn history_positions_reach_only_controllers_that_asked_for_them() {
        let mut screen = diri_terminal_state::HeadlessScreen::new(8, 2);
        screen.feed(b"one\r\ntwo\r\nthree");
        let snapshot = screen.grid_update(true);
        assert!(snapshot.history.is_some());
        screen.feed(b"\r\nfour");
        let delta = screen.grid_update(false);
        for (minor, styles, history) in [(18, true, false), (23, true, false), (23, true, true)] {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            connection.protocol_minor = minor;
            connection.terminal_styles = styles;
            connection.grid_history = history;
            connection
                .queue(RemoteMessage::HelloAck(HelloAck {
                    protocol: diri_proto::remote_pty::ProtocolVersion::CURRENT,
                    holder_build_id: "holder".into(),
                    session_incarnation: "incarnation".into(),
                    capabilities: ANNOTATED_HOLDER_CAPABILITIES.to_vec(),
                    controller_epoch: 1,
                    process_state: diri_proto::remote_pty::RemoteProcessState::Running { pid: 7 },
                    child_identity: None,
                    output_offset: 0,
                    snapshot_sequence: 1,
                    foreground_pid: None,
                    grid_resume: None,
                }))
                .unwrap();
            connection
                .queue(RemoteMessage::FullSnapshot(FullSnapshot {
                    sequence: 1,
                    alt_screen: false,
                    bracketed_paste: false,
                    mouse: Default::default(),
                    grid: snapshot.clone(),
                }))
                .unwrap();
            connection
                .queue(RemoteMessage::GridDelta(
                    diri_proto::remote_pty::GridDelta {
                        sequence: 2,
                        alt_screen: false,
                        bracketed_paste: false,
                        mouse: Default::default(),
                        grid: delta.clone(),
                    },
                ))
                .unwrap();
            let messages = RemoteCodec::new().feed(&connection.outbound).unwrap();
            let mut grids = 0;
            for message in &messages {
                match message {
                    RemoteMessage::HelloAck(ack) => assert_eq!(
                        ack.capabilities
                            .contains(&diri_proto::remote_pty::RemoteCapability::GridHistory),
                        history
                    ),
                    RemoteMessage::FullSnapshot(value) => {
                        grids += 1;
                        assert_eq!(value.grid.history.is_some(), history);
                    }
                    RemoteMessage::GridDelta(value) => {
                        grids += 1;
                        assert_eq!(value.grid.history, delta.history.filter(|_| history));
                    }
                    _ => {}
                }
            }
            assert_eq!(grids, 2, "minor {minor}");
        }
    }

    #[test]
    fn pending_bytes_compact_after_a_complete_write() {
        let mut pending = PendingBytes::default();
        pending.push(b"one");
        pending.consume(2);
        assert_eq!(pending.remaining(), b"e");
        pending.consume(1);
        assert!(pending.is_empty());
        pending.push(b"two");
        assert_eq!(pending.remaining(), b"two");
    }

    fn waiting_holder() -> (tempfile::TempDir, Holder, LaunchRequest) {
        waiting_holder_running(&["/bin/sh", "-c", "read -r go; printf final-tail; exit 42"])
    }

    fn waiting_holder_running(argv: &[&str]) -> (tempfile::TempDir, Holder, LaunchRequest) {
        let temp = tempfile::tempdir().unwrap();
        let roots = StatePaths::from_root(temp.path().join("state")).unwrap();
        let request = LaunchRequest {
            session_id: format!("tail-{}", random_hex(8).unwrap()),
            session_token: diri_proto::remote_pty::SessionToken::new(
                "0123456789abcdef0123456789abcdef",
            )
            .unwrap(),
            argv: argv.iter().map(|argument| (*argument).to_owned()).collect(),
            cwd: "/".into(),
            environment: vec![],
            cols: 80,
            rows: 24,
            persistence: diri_proto::remote_pty::PersistenceCapability::NonPersistent,
            keyboard_enhancements: false,
        };
        let paths = roots.session(&request.session_id).unwrap();
        paths.ensure().unwrap();
        let pty = Pty::spawn(&PtySpec {
            argv: request.argv.clone(),
            env: vec![],
            cwd: "/".into(),
            cols: 80,
            rows: 24,
        })
        .unwrap();
        let watcher = ExitWatcher::new(pty.pid()).unwrap();
        let reader = pty.reader().unwrap();
        reader.set_nonblocking(true).unwrap();
        let writer = pty.writer().unwrap();
        let mut state = SessionState::new(
            &request,
            "incarnation".into(),
            pty.pid(),
            pty.child_identity(),
        );
        state.controller_epoch = 1;
        let state_path = paths.state.clone();
        let checkpoint =
            diri_pty::checkpoint::CheckpointWriter::new("tail-exit-test", move |state| {
                write_state(&state_path, &state)
            })
            .unwrap();
        let socket = paths.socket.clone();
        let holder = Holder {
            // The fixture has no descendants; guard behavior is covered by the
            // real Helper e2e. This test controls the exact reap→tail interval.
            process_guard: ProcessGuard {
                lifetime: None,
                child: None,
                watcher: None,
            },
            checkpoint,
            _lock: acquire_lock(&paths.lock).unwrap(),
            listener: UnixListener::bind(&socket).unwrap(),
            log: OutputLog::open(&paths.output).unwrap(),
            paths,
            pty,
            pty_reader: Some(reader),
            pty_writer: writer,
            exit_watcher: Some(watcher),
            pending_exit: None,
            stop: None,
            screen: HeadlessScreen::new(80, 24),
            state,
            connection: None,
            pending_connection: None,
            pending_input: PendingBytes::default(),
            dirty_since: None,
            last_output: None,
            last_grid_publication: None,
            published_filled: 0,
            batch_filled: 0,
            repaint_hold: None,
            pending_output: Vec::new(),
            pending_output_offset: 0,
            interactive_grid_budget: 0,
            last_persisted_offset: 0,
            controller_protocol_minor: 0,
            reset_generation: 0,
            reset_output_offset: 0,
            last_foreground_pid: None,
            foreground_probe_deadline: None,
            degraded: Degraded::default(),
        };
        (temp, holder, request)
    }

    /// A line edit on the cursor's row is published on the leading edge
    /// like output that adds; an erase anywhere else still gives its redraw
    /// the whole interval.
    #[test]
    fn a_line_edit_is_not_held_like_a_repaint() {
        let (_temp, mut holder, _request) = waiting_holder();
        let long_ago = Instant::now() - Duration::from_secs(1);
        holder
            .consume_output(b"row one\r\nrow two\r\n$ echo hello world")
            .unwrap();
        holder.emit_grid_delta().unwrap();
        for edit in [&b"\x08 \x08"[..], b"\r\x1b[K$ true"] {
            holder.last_grid_publication = Some(long_ago);
            holder.consume_output(edit).unwrap();
            let since = holder.dirty_since.unwrap();
            assert!(
                holder.grid_due().unwrap() < since + DIFF_COALESCE,
                "{edit:?} is due on the leading edge"
            );
            holder.emit_grid_delta().unwrap();
        }
        holder.last_grid_publication = Some(long_ago);
        holder.consume_output(b"\x1b[H\x1b[2J").unwrap();
        let since = holder.dirty_since.unwrap();
        assert_eq!(holder.grid_due(), Some(since + REPAINT_HOLD));
    }

    /// An erase holds its diff (even after a keystroke) until the redraw
    /// returns the content or [`REPAINT_HOLD`] passes; a keystroke that
    /// removes at most one row, a closed synchronized update, and additive
    /// output never hold.
    #[test]
    fn a_destructive_repaint_holds_its_diff_until_the_redraw() {
        let (_temp, mut holder, _request) = waiting_holder();
        holder.screen = holder_screen(20, 4, false);
        let full = b"\x1b[Haaaaaaaaaaaaaaaaaaaa\r\nbbbbbbbbbbbbbbbbbbbb\r\ncccccccccccccccccccc";
        holder.consume_output(full).unwrap();
        holder.emit_grid_delta().unwrap();

        holder.interactive_grid_budget = INTERACTIVE_GRID_BUDGET;
        holder.consume_output(b"\x1b[H\x1b[2J").unwrap();
        let opened = holder.dirty_since.unwrap();
        assert_eq!(holder.repaint_hold, Some(opened + REPAINT_HOLD));
        assert_eq!(holder.grid_due(), Some(opened + REPAINT_HOLD));
        holder.consume_output(full).unwrap();
        assert_eq!(
            holder.repaint_hold, None,
            "the redraw ends the hold at once"
        );
        holder.emit_grid_delta().unwrap();

        // A redraw read in pieces is held to its end, though the first piece
        // leaves the screen no shorter than a kill-line or a line edit would.
        for budget in [INTERACTIVE_GRID_BUDGET, 0] {
            for cut in [22, 10] {
                holder.interactive_grid_budget = budget;
                holder.consume_output(b"\x1b[H\x1b[2J").unwrap();
                let opened = holder.dirty_since.unwrap();
                let (redraw, tail) = full.split_at(full.len() - cut);
                holder.consume_output(redraw).unwrap();
                assert_eq!(
                    holder.repaint_hold,
                    Some(opened + REPAINT_HOLD),
                    "budget {budget}, {cut} bytes missing"
                );
                holder.consume_output(tail).unwrap();
                assert_eq!(holder.repaint_hold, None);
                holder.emit_grid_delta().unwrap();
            }
        }

        // Backspace over a character, and a kill-line of one whole row.
        holder.interactive_grid_budget = INTERACTIVE_GRID_BUDGET;
        holder.consume_output(b"\x08\x1b[K").unwrap();
        assert_eq!(holder.repaint_hold, None);
        holder.consume_output(b"\r\x1b[2K").unwrap();
        assert_eq!(holder.repaint_hold, None);
        holder.emit_grid_delta().unwrap();

        // Without a keystroke, any loss holds; a closed synchronized update
        // is a whole frame and does not.
        holder.interactive_grid_budget = 0;
        holder.consume_output(b"\x1b[H\x1b[2K").unwrap();
        assert!(holder.repaint_hold.is_some());
        holder.emit_grid_delta().unwrap();
        holder
            .consume_output(b"\x1b[?2026h\x1b[2J\x1b[?2026l")
            .unwrap();
        assert_eq!(holder.repaint_hold, None);
        holder.emit_grid_delta().unwrap();
        holder.consume_output(b"more").unwrap();
        assert_eq!(holder.repaint_hold, None);
        // Additive output is due on the leading edge, never later than the
        // coalescing interval.
        assert_eq!(
            holder.grid_due(),
            Some(grid_due(
                holder.dirty_since.unwrap(),
                holder.last_output.unwrap(),
                holder.last_grid_publication,
            ))
        );
    }

    /// Only a Holder launched with `keyboardEnhancements` answers `CSI ? u`
    /// and lets its program change the flags, and it names
    /// `kitty-keyboard-v1` only to an enhanced controller at minor 20 or
    /// above. A launch without the field (every older Engine) keeps the
    /// disabled parser: the query goes unanswered and a push changes nothing.
    #[test]
    fn kitty_keyboard_is_negotiated_only_when_the_launch_asked() {
        let mut disabled = holder_screen(80, 24, false);
        disabled.feed(b"\x1b[?u\x1b[>1u");
        assert!(!disabled.take_replies().windows(3).any(|w| w == b"?0u"));
        assert_eq!(
            disabled
                .keyboard_state()
                .enhancements
                .map(|flags| flags.bits()),
            Some(0)
        );
        let mut enabled = holder_screen(80, 24, true);
        enabled.feed(b"\x1b[?u\x1b[>1u\x1b[?u");
        assert_eq!(enabled.take_replies(), b"\x1b[?0u\x1b[?1u");
        assert_eq!(
            enabled
                .keyboard_state()
                .enhancements
                .map(|flags| flags.bits()),
            Some(1)
        );

        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        let incarnation = holder.state.session_incarnation.clone();
        let hello = |minor: u16, enhanced: bool| Hello {
            protocol: diri_proto::remote_pty::ProtocolVersion { major: 1, minor },
            local_build_id: "fixture".into(),
            session_id: request.session_id.clone(),
            session_token: request.session_token.clone(),
            expected_incarnation: Some(incarnation.clone()),
            requested_role: diri_proto::remote_pty::RemoteRole::Controller,
            client_nonce: "fixture-nonce".into(),
            required_capabilities: if enhanced {
                vec![diri_proto::remote_pty::RemoteCapability::EnhancedKeyboard]
            } else {
                vec![]
            },
            last_acknowledged_output_offset: None,
            last_acknowledged_grid_sequence: None,
            grid_resume: None,
        };
        let named = |holder: &mut Holder, minor, enhanced| {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            holder
                .handshake(&mut connection, hello(minor, enhanced))
                .unwrap();
            let messages = RemoteCodec::new().feed(&connection.outbound).unwrap();
            let RemoteMessage::HelloAck(ack) = &messages[0] else {
                panic!("HelloAck first")
            };
            ack.capabilities
                .contains(&diri_proto::remote_pty::RemoteCapability::KittyKeyboard)
        };
        holder.screen = holder_screen(80, 24, false);
        assert!(!named(&mut holder, 20, true), "not negotiating");
        holder.screen = holder_screen(80, 24, true);
        assert!(named(&mut holder, 20, true));
        assert!(!named(&mut holder, 19, true), "older controller");
        assert!(!named(&mut holder, 20, false), "legacy keyboard controller");
    }

    #[test]
    fn enhanced_admission_precedes_epoch_change_and_late_activation_only_closes_bridge() {
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        holder.screen = HeadlessScreen::new_with_keyboard_enhancements(80, 24);
        holder.screen.feed(b"\x1b[=5u");
        let before_epoch = holder.state.controller_epoch;
        let before_pid = holder.pty.pid();
        let hello = |capable| Hello {
            protocol: diri_proto::remote_pty::ProtocolVersion::CURRENT,
            local_build_id: "fixture".into(),
            session_id: request.session_id.clone(),
            session_token: request.session_token.clone(),
            expected_incarnation: Some(holder.state.session_incarnation.clone()),
            requested_role: diri_proto::remote_pty::RemoteRole::Controller,
            client_nonce: "fixture-nonce".into(),
            required_capabilities: if capable {
                vec![diri_proto::remote_pty::RemoteCapability::EnhancedKeyboard]
            } else {
                vec![]
            },
            last_acknowledged_output_offset: None,
            last_acknowledged_grid_sequence: None,
            grid_resume: None,
        };
        let legacy = hello(false);
        let capable = hello(true);
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        assert_eq!(
            holder
                .handshake(&mut connection, legacy)
                .unwrap_err()
                .kind(),
            io::ErrorKind::Unsupported
        );
        assert_eq!(holder.state.controller_epoch, before_epoch);
        assert!(connection.epoch.is_none());
        holder.handshake(&mut connection, capable).unwrap();
        assert_eq!(holder.state.controller_epoch, before_epoch + 1);
        assert!(connection.enhanced_keyboard);
        connection.outbound.clear();
        holder.screen.grid_update(false);
        holder.screen.feed(b"\x1b[=7u");
        holder.connection = Some(connection);
        holder.emit_grid_delta().unwrap();
        let mut connection = holder.connection.take().unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        let RemoteMessage::InputModes(modes) = &published[0] else {
            panic!("mode prefix")
        };
        assert_eq!(modes.keyboard.unwrap().enhancements.unwrap().bits(), 7);
        let RemoteMessage::GridDelta(grid) = &published[1] else {
            panic!("matching delta")
        };
        assert_eq!(modes.sequence, grid.sequence);
        assert!(
            grid.grid.changed_rows.is_empty(),
            "mode-only change needs no cell payload"
        );
        let full_keyboard = holder.screen.keyboard_snapshot().unwrap();
        holder.screen.restore_keyboard_state(Default::default());
        assert_eq!(holder.screen.input_keyboard_state(), None);
        assert_eq!(
            holder
                .handle_message(
                    &mut connection,
                    RemoteMessage::Terminal(Frame::input(b"unknown-input".to_vec()))
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::Unsupported
        );
        assert!(holder.pending_input.is_empty());
        assert!(holder.screen.restore_keyboard_snapshot(&full_keyboard));
        // Simulate an already admitted legacy controller before a later mode
        // activation; input must fail before queueing or reaching the PTY.
        connection.enhanced_keyboard = false;
        assert_eq!(
            holder
                .handle_message(
                    &mut connection,
                    RemoteMessage::Terminal(Frame::input(b"must-not-reach-child".to_vec()))
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::Unsupported
        );
        assert!(holder.pending_input.is_empty());
        holder.connection = Some(connection);
        holder.emit_grid_delta().unwrap();
        assert!(holder.connection.is_none());
        assert_eq!(holder.pty.pid(), before_pid);
        assert!(matches!(
            holder.state.process_state,
            RemoteProcessState::Running { .. }
        ));
        assert!(holder.pty.try_wait().unwrap().is_none());
        holder.pty_writer.write_all(b"go\n").unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            holder.drain_pty().unwrap();
            if holder.pty.try_wait().unwrap().is_some() {
                break;
            }
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    #[test]
    fn terminal_clear_keeps_the_cursor_line_and_publishes_a_reset_boundary() {
        use diri_proto::remote_pty::{
            PROTOCOL_MAJOR, PROTOCOL_MINOR, RemoteCapability, ScrollbackRequest, TerminalClear,
        };
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        let incarnation = holder.state.session_incarnation.clone();
        let hello_incarnation = incarnation.clone();
        let hello = move |capabilities: Vec<RemoteCapability>, minor: u16| Hello {
            protocol: diri_proto::remote_pty::ProtocolVersion {
                major: PROTOCOL_MAJOR,
                minor,
            },
            local_build_id: "fixture".into(),
            session_id: request.session_id.clone(),
            session_token: request.session_token.clone(),
            expected_incarnation: Some(hello_incarnation.clone()),
            requested_role: diri_proto::remote_pty::RemoteRole::Controller,
            client_nonce: "fixture-nonce".into(),
            required_capabilities: capabilities,
            last_acknowledged_output_offset: None,
            last_acknowledged_grid_sequence: None,
            grid_resume: None,
        };
        let both = || {
            vec![
                RemoteCapability::TerminalReset,
                RemoteCapability::TerminalClear,
            ]
        };
        // Bound to minor 22 and to the reset boundary that announces it.
        for (capabilities, minor) in [
            (
                both(),
                diri_proto::remote_pty::TERMINAL_CLEAR_PROTOCOL_MINOR - 1,
            ),
            (vec![RemoteCapability::TerminalClear], PROTOCOL_MINOR),
        ] {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            assert_eq!(
                holder
                    .handshake(&mut connection, hello(capabilities, minor))
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::Unsupported
            );
        }
        let clear = |controller_epoch: u64, expected_incarnation: &str| {
            RemoteMessage::TerminalClear(TerminalClear {
                controller_epoch,
                expected_incarnation: expected_incarnation.to_owned(),
            })
        };

        // A controller that only negotiated reset cannot clear, and its
        // HelloAck does not advertise the capability.
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut reset_only = Connection::new(stream);
        holder
            .handshake(
                &mut reset_only,
                hello(vec![RemoteCapability::TerminalReset], PROTOCOL_MINOR),
            )
            .unwrap();
        let published = RemoteCodec::new().feed(&reset_only.outbound).unwrap();
        assert!(published.iter().any(|message| matches!(
            message,
            RemoteMessage::HelloAck(value)
                if value.capabilities.contains(&RemoteCapability::TerminalReset)
                    && !value.capabilities.contains(&RemoteCapability::TerminalClear)
        )));
        let reset_only_epoch = reset_only.epoch.unwrap();
        assert_eq!(
            holder
                .handle_message(&mut reset_only, clear(reset_only_epoch, &incarnation))
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        holder
            .handshake(&mut connection, hello(both(), PROTOCOL_MINOR))
            .unwrap();
        assert!(connection.terminal_clear);
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        assert!(published.iter().any(|message| matches!(
            message,
            RemoteMessage::HelloAck(value)
                if value.capabilities.contains(&RemoteCapability::TerminalClear)
        )));
        let epoch = connection.epoch.unwrap();
        connection.outbound.clear();
        for line in 0..30 {
            holder.screen.feed(format!("out {line}\r\n").as_bytes());
        }
        holder.screen.feed(b"$ echo typed");
        holder.screen.grid_update(false);
        assert!(
            holder.screen.scrollback_cells(0, 100).row_count
                > HeadlessScreen::new(80, 24)
                    .scrollback_cells(0, 100)
                    .row_count
        );

        for (stale_epoch, wrong_incarnation) in
            [(epoch + 1, incarnation.as_str()), (epoch, "other")]
        {
            assert_eq!(
                holder
                    .handle_message(&mut connection, clear(stale_epoch, wrong_incarnation))
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::PermissionDenied
            );
        }
        assert_eq!(holder.reset_generation, 0);
        assert!(
            connection.outbound.is_empty(),
            "a refused clear publishes nothing"
        );

        holder.pending_output = b"tail".to_vec();
        holder.pending_output_offset = 0;
        holder.state.output_offset = 4;
        let before_sequence = holder.state.snapshot_sequence;
        holder
            .handle_message(&mut connection, clear(epoch, &incarnation))
            .unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        assert!(
            matches!(&published[0], RemoteMessage::Terminal(_)),
            "pending output first"
        );
        let RemoteMessage::TerminalResetState(boundary) = &published[1] else {
            panic!("boundary before the snapshot: {published:?}")
        };
        let RemoteMessage::FullSnapshot(snapshot) = &published[3] else {
            panic!("full snapshot: {published:?}")
        };
        assert_eq!(boundary.generation, 1);
        assert_eq!(boundary.sequence, snapshot.sequence);
        assert_eq!(snapshot.sequence, before_sequence + 1);
        assert_eq!(holder.screen.lines(), vec!["$ echo typed"]);
        assert!(
            snapshot.grid.changed_rows[0].cells[..12]
                .iter()
                .map(|cell| char::from_u32(cell.scalar).unwrap())
                .eq("$ echo typed".chars()),
            "the prompt line stays at the top"
        );
        assert_eq!(holder.state.output_offset, 4, "the raw log is untouched");

        connection.outbound.clear();
        holder
            .handle_message(
                &mut connection,
                RemoteMessage::ScrollbackRequest(ScrollbackRequest {
                    request_id: 1,
                    first_row: 0,
                    max_rows: 100,
                }),
            )
            .unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        let RemoteMessage::ScrollbackResponse(response) = &published[0] else {
            panic!("scrollback: {published:?}")
        };
        assert_eq!(
            response.result.row_count,
            HeadlessScreen::new(80, 24)
                .scrollback_cells(0, 100)
                .row_count,
            "history is gone"
        );

        // The alternate screen belongs to its program: nothing changes.
        connection.outbound.clear();
        holder.screen.feed(b"\x1b[?1049hfull screen");
        holder.screen.grid_update(false);
        holder
            .handle_message(&mut connection, clear(epoch, &incarnation))
            .unwrap();
        assert!(connection.outbound.is_empty());
        assert_eq!(holder.reset_generation, 1);
        assert!(
            holder.pty.try_wait().unwrap().is_none(),
            "the child is untouched"
        );
    }

    #[test]
    fn terminal_reset_flushes_output_then_publishes_a_boundary_with_a_blank_snapshot() {
        use diri_proto::remote_pty::{
            PROTOCOL_MAJOR, PROTOCOL_MINOR, RemoteCapability, ScrollbackRequest, TerminalReset,
        };
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        let incarnation = holder.state.session_incarnation.clone();
        let hello_incarnation = incarnation.clone();
        let hello = move |capabilities: Vec<RemoteCapability>, minor: u16| Hello {
            protocol: diri_proto::remote_pty::ProtocolVersion {
                major: PROTOCOL_MAJOR,
                minor,
            },
            local_build_id: "fixture".into(),
            session_id: request.session_id.clone(),
            session_token: request.session_token.clone(),
            expected_incarnation: Some(hello_incarnation.clone()),
            requested_role: diri_proto::remote_pty::RemoteRole::Controller,
            client_nonce: "fixture-nonce".into(),
            required_capabilities: capabilities,
            last_acknowledged_output_offset: None,
            last_acknowledged_grid_sequence: None,
            grid_resume: None,
        };
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        // The capability is bound to protocol minor 15; an older controller
        // cannot request it even if it knows the name.
        assert_eq!(
            holder
                .handshake(
                    &mut connection,
                    hello(vec![RemoteCapability::TerminalReset], 14)
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::Unsupported
        );
        holder
            .handshake(
                &mut connection,
                hello(vec![RemoteCapability::TerminalReset], PROTOCOL_MINOR),
            )
            .unwrap();
        assert!(connection.terminal_reset);
        let epoch = connection.epoch.unwrap();
        let reset = |controller_epoch: u64, expected_incarnation: &str| {
            RemoteMessage::TerminalReset(TerminalReset {
                controller_epoch,
                expected_incarnation: expected_incarnation.to_owned(),
            })
        };
        connection.outbound.clear();
        holder
            .screen
            .feed(b"\x1b]0;busy\x07\x1b[?2004hvisible before reset\r\n");
        holder.screen.grid_update(false);
        // Bytes parsed but not yet published must reach the client before the
        // boundary, so its raw log never ends up ahead of its grid.
        holder.pending_output = b"tail".to_vec();
        holder.pending_output_offset = 0;
        holder.state.output_offset = 4;

        for (stale_epoch, wrong_incarnation) in
            [(epoch + 1, incarnation.as_str()), (epoch, "other")]
        {
            assert_eq!(
                holder
                    .handle_message(&mut connection, reset(stale_epoch, wrong_incarnation))
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::PermissionDenied
            );
        }
        assert_eq!(holder.reset_generation, 0);
        assert_eq!(holder.screen.lines(), vec!["visible before reset"]);
        assert!(
            connection.outbound.is_empty(),
            "a refused reset publishes nothing"
        );

        let before_sequence = holder.state.snapshot_sequence;
        holder
            .handle_message(&mut connection, reset(epoch, &incarnation))
            .unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        let RemoteMessage::Terminal(frame) = &published[0] else {
            panic!("pending output first: {published:?}")
        };
        assert_eq!(frame.output_payload().unwrap(), (0, b"tail".as_slice()));
        let RemoteMessage::TerminalResetState(boundary) = &published[1] else {
            panic!("boundary before the snapshot: {published:?}")
        };
        assert_eq!(boundary.generation, 1);
        assert_eq!(boundary.incarnation, incarnation);
        assert_eq!(boundary.output_offset, 4);
        let RemoteMessage::InputModes(modes) = &published[2] else {
            panic!("modes: {published:?}")
        };
        let RemoteMessage::FullSnapshot(snapshot) = &published[3] else {
            panic!("full snapshot: {published:?}")
        };
        assert_eq!(published.len(), 4);
        assert_eq!(snapshot.sequence, before_sequence + 1);
        assert_eq!(boundary.sequence, snapshot.sequence);
        assert_eq!(modes.sequence, snapshot.sequence);
        assert!(snapshot.grid.is_full_snapshot);
        assert!(!snapshot.bracketed_paste);
        assert!(
            snapshot
                .grid
                .changed_rows
                .iter()
                .flat_map(|row| &row.cells)
                .all(|cell| *cell == diri_proto::grid::GridCell::BLANK)
        );
        assert!(holder.screen.lines().is_empty());
        assert_eq!(holder.screen.title(), None);
        assert!(holder.pending_output.is_empty());
        assert_eq!(holder.reset_generation, 1);
        assert_eq!(holder.reset_output_offset, 4);
        assert_eq!(holder.state.output_offset, 4, "the raw log is untouched");

        // History before the boundary is gone for good.
        connection.outbound.clear();
        holder
            .handle_message(
                &mut connection,
                RemoteMessage::ScrollbackRequest(ScrollbackRequest {
                    request_id: 1,
                    first_row: 0,
                    max_rows: 100,
                }),
            )
            .unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        let RemoteMessage::ScrollbackResponse(response) = &published[0] else {
            panic!("scrollback: {published:?}")
        };
        let fresh = HeadlessScreen::new(80, 24).scrollback_cells(0, 100);
        assert_eq!(response.result.row_count, fresh.row_count);
        assert_eq!(response.result.payload, fresh.payload);

        // The first publication after a reset is a full grid carrying the
        // same boundary, so a client cannot diff against pre-reset cells.
        connection.outbound.clear();
        holder.screen.feed(b"after");
        holder.connection = Some(connection);
        holder.emit_grid_delta().unwrap();
        let mut connection = holder.connection.take().unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        let RemoteMessage::TerminalResetState(boundary) = &published[0] else {
            panic!("boundary: {published:?}")
        };
        assert_eq!(boundary.generation, 1);
        let RemoteMessage::FullSnapshot(snapshot) = &published[2] else {
            panic!("full snapshot after reset: {published:?}")
        };
        assert_eq!(boundary.sequence, snapshot.sequence);
        assert!(
            snapshot.grid.changed_rows[0].cells[..5]
                .iter()
                .map(|cell| char::from_u32(cell.scalar).unwrap())
                .eq("after".chars())
        );

        // Every further reset advances the generation.
        connection.outbound.clear();
        holder
            .handle_message(&mut connection, reset(epoch, &incarnation))
            .unwrap();
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        assert!(matches!(
            &published[0],
            RemoteMessage::TerminalResetState(boundary) if boundary.generation == 2
        ));

        // A controller that did not negotiate the capability is told so in
        // its HelloAck and cannot reset, while the Holder keeps running.
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut legacy = Connection::new(stream);
        holder
            .handshake(&mut legacy, hello(vec![], PROTOCOL_MINOR))
            .unwrap();
        assert!(!legacy.terminal_reset);
        let published = RemoteCodec::new().feed(&legacy.outbound).unwrap();
        let acknowledgement = published
            .iter()
            .find_map(|message| match message {
                RemoteMessage::HelloAck(value) => Some(value),
                _ => None,
            })
            .expect("HelloAck");
        assert!(
            !acknowledgement
                .capabilities
                .contains(&RemoteCapability::TerminalReset)
        );
        assert!(
            !published
                .iter()
                .any(|message| matches!(message, RemoteMessage::TerminalResetState(_))),
            "legacy controllers never see the boundary message"
        );
        let legacy_epoch = legacy.epoch.unwrap();
        assert_eq!(
            holder
                .handle_message(&mut legacy, reset(legacy_epoch, &incarnation))
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );
        assert_eq!(holder.reset_generation, 2);
        assert!(
            holder.pty.try_wait().unwrap().is_none(),
            "the child is untouched"
        );
    }

    /// A full disk (ENOSPC on the output log, a checkpoint worker that
    /// cannot write) degrades persistence; it must not end `run`, whose
    /// return drops the guard pipe and SIGKILLs the Agent's group. The
    /// Agent runs to its own exit, offsets stay continuous in memory and the
    /// retried checkpoint records the genuine exit once the disk accepts.
    #[test]
    fn full_disk_degrades_persistence_without_ending_the_agent() {
        let (_temp, mut holder, _request) =
            waiting_holder_running(&["/bin/sh", "-c", "head -c 1200000 /dev/zero; exit 42"]);
        let socket = holder.paths.socket.clone();
        let state_path = holder.paths.state.clone();
        let output_path = holder.paths.output.clone();
        holder.log.fail_appends = Some(io::ErrorKind::StorageFull);
        holder.checkpoint =
            diri_pty::checkpoint::CheckpointWriter::new("full-disk-test", |_: SessionState| {
                Err(io::Error::new(
                    io::ErrorKind::StorageFull,
                    "No space left on device",
                ))
            })
            .unwrap();
        // Return once the Agent has exited, without signalling it.
        holder.stop = Some(StopState {
            grace_deadline: None,
            flush_deadline: None,
        });
        holder
            .run()
            .expect("persistence failures must not end the Holder");
        let state = read_state(&state_path).unwrap();
        assert_eq!(
            state.process_state,
            RemoteProcessState::Exited {
                code: Some(42),
                signal: None
            },
            "the Agent ran to its own exit and the retried checkpoint recorded it"
        );
        assert_eq!(state.output_offset, 1_200_000, "offsets kept advancing");
        assert_eq!(
            OutputLog::open(&output_path).unwrap().tail_offset(),
            0,
            "the failed log was not written after the failure"
        );
        let _ = fs::remove_file(socket);
    }

    /// EMFILE on accept pauses the listener with a bounded backoff instead
    /// of ending the session or spinning on a readable listener, and the
    /// waiting client is accepted once the pause ends.
    #[test]
    fn accept_failure_backs_off_and_recovers() {
        let (_temp, mut holder, _request) = waiting_holder();
        let socket = holder.paths.socket.clone();
        // As `Holder::new` configures it; the fixture binds a blocking one.
        holder.listener.set_nonblocking(true).unwrap();
        holder.accept_failed(&io::Error::from_raw_os_error(libc::EMFILE));
        assert!(holder.degraded.accept_paused_until.is_some());
        assert_eq!(holder.degraded.accept_backoff, ACCEPT_RETRY_MIN);
        let timeout = holder.poll_timeout_ms();
        assert!(
            (0..=ACCEPT_RETRY_MIN.as_millis() as libc::c_int).contains(&timeout),
            "the pause bounds the poll: {timeout}"
        );
        holder.accept_failed(&io::Error::from_raw_os_error(libc::EMFILE));
        assert_eq!(holder.degraded.accept_backoff, ACCEPT_RETRY_MIN * 2);
        for _ in 0..20 {
            holder.accept_failed(&io::Error::from_raw_os_error(libc::EMFILE));
        }
        assert_eq!(holder.degraded.accept_backoff, ACCEPT_RETRY_MAX);

        let _client = UnixStream::connect(&socket).unwrap();
        holder.accept_connection();
        assert!(holder.pending_connection.is_some());
        assert!(
            holder.degraded.accept_backoff.is_zero(),
            "a successful accept resets the backoff"
        );
        holder.pty.kill_group(libc::SIGKILL).unwrap();
        let _ = holder.pty.wait_draining(diri_pty::KILL_REAP_TIMEOUT);
        drop(holder);
        let _ = fs::remove_file(socket);
    }

    #[test]
    fn reaped_child_rejects_signal_before_tail_checkpoint_says_exited() {
        let (_temp, mut holder, _request) = waiting_holder();
        let socket = holder.paths.socket.clone();
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        connection.epoch = Some(1);
        connection.protocol_minor = diri_proto::remote_pty::STOP_SESSION_PROTOCOL_MINOR;
        let stale = holder
            .handle_message(
                &mut connection,
                RemoteMessage::StopSession(diri_proto::remote_pty::StopSession {
                    controller_epoch: 2,
                }),
            )
            .unwrap_err();
        assert_eq!(stale.kind(), io::ErrorKind::PermissionDenied);
        connection.protocol_minor = diri_proto::remote_pty::STOP_SESSION_PROTOCOL_MINOR - 1;
        let old = holder
            .handle_message(
                &mut connection,
                RemoteMessage::StopSession(diri_proto::remote_pty::StopSession {
                    controller_epoch: 1,
                }),
            )
            .unwrap_err();
        assert_eq!(old.kind(), io::ErrorKind::PermissionDenied);
        assert!(holder.stop.is_none());
        holder.pty_writer.write_all(b"go\n").unwrap();
        // Keep draining as the real owner loop does; waiting before draining a
        // PTY can stall child exit on macOS. Stop before committing exit facts.
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            holder.drain_pty().unwrap();
            if holder.pty.try_wait().unwrap().is_some() {
                break;
            }
            assert!(Instant::now() < deadline, "fixture child did not exit");
            std::thread::sleep(Duration::from_millis(1));
        }
        holder.record_exit().unwrap();
        assert!(holder.exit_watcher.is_none());
        assert!(holder.pending_exit.is_some());
        assert!(matches!(
            holder.state.process_state,
            RemoteProcessState::Running { .. }
        ));
        let error = holder
            .handle_message(
                &mut connection,
                RemoteMessage::Signal(diri_proto::remote_pty::Signal {
                    controller_epoch: 1,
                    signal: libc::SIGTERM,
                }),
            )
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotConnected);
        holder.begin_stop().unwrap();
        assert!(
            holder.stop.as_ref().unwrap().grace_deadline.is_none(),
            "no escalation after reap"
        );
        assert!(
            !holder.advance_stop().unwrap(),
            "tail must precede completed stop"
        );
        holder.drain_pty().unwrap();
        assert!(holder.pty_reader.is_none());
        let exit = holder.pending_exit.take().unwrap();
        holder.finish_exit(exit).unwrap();
        assert_eq!(
            holder.state.process_state,
            RemoteProcessState::Exited {
                code: Some(42),
                signal: None
            }
        );
        assert!(holder.advance_stop().unwrap());
        drop(holder);
        let _ = fs::remove_file(socket);
    }

    fn image_hello(request: &LaunchRequest, incarnation: &str, minor: u16) -> Hello {
        Hello {
            protocol: diri_proto::remote_pty::ProtocolVersion {
                major: diri_proto::remote_pty::PROTOCOL_MAJOR,
                minor,
            },
            local_build_id: "fixture".into(),
            session_id: request.session_id.clone(),
            session_token: request.session_token.clone(),
            expected_incarnation: Some(incarnation.to_owned()),
            requested_role: diri_proto::remote_pty::RemoteRole::Controller,
            client_nonce: "fixture-nonce".into(),
            required_capabilities: vec![],
            last_acknowledged_output_offset: None,
            last_acknowledged_grid_sequence: None,
            grid_resume: None,
        }
    }

    #[test]
    fn controller_epoch_model_rejects_old_claims_and_exhaustion() {
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        let hello = image_hello(
            &request,
            &holder.state.session_incarnation,
            diri_proto::remote_pty::ProtocolVersion::CURRENT.minor,
        );
        // Run the same attach traces at ordinary and terminal u64 epochs.
        for initial in [0, u64::MAX - 2] {
            holder.state.controller_epoch = initial;
            let mut model_epoch = u128::from(initial);
            let mut attached = Vec::new();
            for _ in 0..4 {
                let (stream, _peer) = UnixStream::pair().unwrap();
                let mut connection = Connection::new(stream);
                let admission = holder.handshake(&mut connection, hello.clone());
                if model_epoch < u128::from(u64::MAX) {
                    model_epoch += 1;
                    admission.unwrap();
                    assert_eq!(connection.epoch.map(u128::from), Some(model_epoch));
                    attached.push(connection);
                } else {
                    assert!(admission.is_err());
                    assert!(connection.epoch.is_none());
                }
                assert_eq!(u128::from(holder.state.controller_epoch), model_epoch);
                for prior in &mut attached {
                    let epoch = prior.epoch.unwrap();
                    let input = RemoteMessage::Terminal(Frame::input(Vec::new()));
                    let result = holder.handle_message(prior, input);
                    if u128::from(epoch) == model_epoch {
                        result.unwrap();
                    } else {
                        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
                    }
                }
            }
        }
    }

    /// A Kitty transmit-and-display of raw RGBA pixels.
    fn kitty_rgba(width: u32, height: u32, pixels: &[u8]) -> Vec<u8> {
        use base64::Engine as _;
        format!(
            "\x1b_Ga=T,f=32,s={width},v={height},i=5,q=2;{}\x1b\\",
            base64::engine::general_purpose::STANDARD.encode(pixels)
        )
        .into_bytes()
    }

    fn image_anchor_keys(messages: &[RemoteMessage]) -> Vec<String> {
        messages
            .iter()
            .filter_map(|message| match message {
                RemoteMessage::FullSnapshot(snapshot) => Some(&snapshot.grid),
                RemoteMessage::GridDelta(delta) => Some(&delta.grid),
                _ => None,
            })
            .flat_map(|grid| &grid.changed_rows)
            .flat_map(|row| &row.metadata.links)
            .filter_map(|link| diri_proto::inline_image::ImageAnchor::parse(&link.uri))
            .map(|anchor| anchor.key)
            .collect()
    }

    fn read_image(
        holder: &mut Holder,
        connection: &mut Connection,
        key: &str,
        offset: u64,
    ) -> Option<ImageChunk> {
        connection.outbound.clear();
        holder
            .handle_message(
                connection,
                RemoteMessage::ImageRequest(diri_proto::remote_pty::ImageRequest {
                    request_id: 11,
                    key: key.to_owned(),
                    offset,
                }),
            )
            .unwrap();
        let mut published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        assert_eq!(published.len(), 1);
        let Some(RemoteMessage::ImageResponse(response)) = published.pop() else {
            panic!("image response");
        };
        assert_eq!(response.request_id, 11);
        response.image
    }

    #[test]
    fn query_replies_are_answered_in_order_and_left_to_an_older_controller() {
        use diri_proto::remote_pty::{QUERY_REPLIES_PROTOCOL_MINOR, RemoteCapability};
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        holder.screen = holder_screen(80, 24, false);
        let incarnation = holder.state.session_incarnation.clone();
        // A support probe (`OSC 7501` then DA1) around the queries programs
        // block on: CPR, DSR, DECRQM, DA2, text-area size.
        let probe = b"\x1b]7501;?\x1b\\\x1b[6n\x1b[5n\x1b[?2004$p\x1b[>c\x1b[18t\x1b[c";
        let status = diri_terminal_state::PROGRAM_STATUS_QUERY_REPLY;
        let emulator: &[u8] =
            b"\x1b[1;1R\x1b[0n\x1b[?2004;2$y\x1b[>0;2600;1c\x1b[8;24;80t\x1b[?62;22c";
        let every = [status, emulator].concat();

        // Detached, nobody else could answer: every reply, the status query
        // ahead of the attributes that follow it.
        holder.screen.feed(probe);
        assert_eq!(holder.owed_replies(), every);

        let attach = |holder: &mut Holder, minor: u16| {
            let (stream, _peer) = UnixStream::pair().unwrap();
            let mut connection = Connection::new(stream);
            holder
                .handshake(&mut connection, image_hello(&request, &incarnation, minor))
                .unwrap();
            let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
            let RemoteMessage::HelloAck(acknowledgement) = &published[0] else {
                panic!("HelloAck first: {published:?}");
            };
            let told = acknowledgement
                .capabilities
                .contains(&RemoteCapability::QueryReplies);
            assert_eq!(told, connection.query_replies);
            connection
        };

        // An older Engine is not told, and keeps answering `OSC 7501` itself:
        // the Holder leaves exactly that reply out so the program never gets
        // it twice, and still answers everything the Engine never did.
        let old = attach(&mut holder, QUERY_REPLIES_PROTOCOL_MINOR - 1);
        assert!(!old.query_replies);
        holder.connection = Some(old);
        holder.screen.feed(probe);
        assert_eq!(holder.owed_replies(), emulator);

        // A capable Engine is told and answers nothing; the Holder does.
        let capable = attach(&mut holder, QUERY_REPLIES_PROTOCOL_MINOR);
        assert!(capable.query_replies);
        holder.connection = Some(capable);
        holder.screen.feed(probe);
        assert_eq!(holder.owed_replies(), every);

        // A reset (RIS from the controller) keeps the scope.
        holder.screen.reset();
        holder.screen.feed(b"\x1b]7501;?\x07\x1b[c");
        assert_eq!(holder.owed_replies(), [status, b"\x1b[?62;22c"].concat());
    }

    #[test]
    fn color_queries_are_answered_from_the_palette_a_capable_controller_pushed() {
        use diri_proto::remote_pty::QUERY_REPLIES_PROTOCOL_MINOR;
        use diri_proto::{TerminalAppearance, TerminalPalette};
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        holder.screen = holder_screen(80, 24, false);
        let incarnation = holder.state.session_incarnation.clone();
        let palette = |appearance| TerminalPalette {
            appearance,
            foreground: [0x11, 0x22, 0x33],
            background: [0xfa, 0xfb, 0xfc],
            cursor: [0x01, 0x02, 0x03],
            ansi: [[0x40, 0x50, 0x60]; 16],
        };
        let colors = b"\x1b]10;?\x1b\\\x1b]11;?\x07\x1b]4;1;?\x1b\\\x1b[?996n\x1b[c";
        // Before any palette the colors are unknown and stay unanswered.
        holder.screen.feed(colors);
        assert_eq!(holder.owed_replies(), b"\x1b[?62;22c");

        // An older controller cannot push one.
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut old = Connection::new(stream);
        holder
            .handshake(
                &mut old,
                image_hello(&request, &incarnation, QUERY_REPLIES_PROTOCOL_MINOR - 1),
            )
            .unwrap();
        assert_eq!(
            holder
                .handle_message(
                    &mut old,
                    RemoteMessage::TerminalPalette(palette(TerminalAppearance::Dark)),
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut capable = Connection::new(stream);
        holder
            .handshake(
                &mut capable,
                image_hello(&request, &incarnation, QUERY_REPLIES_PROTOCOL_MINOR),
            )
            .unwrap();
        holder
            .handle_message(
                &mut capable,
                RemoteMessage::TerminalPalette(palette(TerminalAppearance::Dark)),
            )
            .unwrap();
        holder.screen.feed(colors);
        assert_eq!(
            String::from_utf8(holder.owed_replies()).unwrap(),
            "\x1b]10;rgb:1111/2222/3333\x1b\\\x1b]11;rgb:fafa/fbfb/fcfc\x07\
             \x1b]4;1;rgb:4040/5050/6060\x1b\\\x1b[?997;1n\x1b[?62;22c"
        );

        // A program that asked for color-scheme reports (DECSET 2031) is
        // told when the pushed appearance flips, and only then. The report
        // goes to the PTY at once, so the screen owes nothing afterwards.
        holder.screen.feed(b"\x1b[?2031h");
        assert!(holder.owed_replies().is_empty());
        // DECRQM reports every mode the shared emulator knows, so modes it
        // learns (2031/2048 here; 2027 with grapheme clustering) need no
        // Holder change.
        holder.screen.feed(b"\x1b[?2031$p\x1b[?2048$p");
        assert_eq!(holder.owed_replies(), b"\x1b[?2031;1$y\x1b[?2048;2$y");
        holder
            .screen
            .set_palette(Some(palette(TerminalAppearance::Light)));
        assert_eq!(holder.owed_replies(), b"\x1b[?997;2n");
        holder
            .screen
            .set_palette(Some(palette(TerminalAppearance::Light)));
        assert!(holder.owed_replies().is_empty());

        // XTVERSION names the terminal and this Helper's build.
        holder.screen.feed(b"\x1b[>0q");
        assert_eq!(
            String::from_utf8(holder.owed_replies()).unwrap(),
            format!("\x1bP>|{}\x1b\\", terminal_version())
        );
    }

    #[test]
    fn query_replies_reach_the_program_through_the_pty() {
        // The program asks for the cursor position and prints the answer it
        // read, hex encoded, so the reply's path through the bounded input
        // queue into the PTY is the one under test.
        let (_temp, mut holder, _request) = waiting_holder_running(&[
            "/bin/sh",
            "-c",
            "stty raw -echo min 0 time 30; printf 'ab\\033[6n'; \
             dd bs=1 count=6 2>/dev/null | od -An -tx1 | tr -d ' \\n'; printf '|done'; sleep 5",
        ]);
        holder.screen = holder_screen(80, 24, false);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !holder.screen.lines().join("").contains("|done") {
            assert!(Instant::now() < deadline, "{:?}", holder.screen.lines());
            holder.drain_pty().unwrap();
            std::thread::sleep(Duration::from_millis(5));
        }
        // ESC [ 1 ; 3 R
        assert!(
            holder.screen.lines().join("").contains("1b5b313b3352|done"),
            "{:?}",
            holder.screen.lines()
        );
        let _ = holder.pty.terminate(Duration::ZERO);
    }

    #[test]
    fn inline_images_are_negotiated_per_controller_and_served_in_bounded_chunks() {
        use diri_proto::remote_pty::{INLINE_IMAGES_PROTOCOL_MINOR, RemoteCapability};
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        holder.screen = holder_screen(80, 24, false);
        let incarnation = holder.state.session_incarnation.clone();
        // 300×300 RGBA: larger than one chunk, so it takes two reads.
        let pixels: Vec<u8> = (0..300 * 300 * 4)
            .map(|index| (index % 251) as u8)
            .collect();
        assert!(pixels.len() > diri_proto::remote_pty::MAX_IMAGE_CHUNK_BYTES);
        holder
            .consume_output(&kitty_rgba(300, 300, &pixels))
            .unwrap();
        assert_eq!(holder.screen.inline_image_bytes(), pixels.len());

        // A controller from before inline-images-v1 (an older Engine) is
        // never told about the capability, never sees an anchor it cannot
        // resolve, and cannot read pixels.
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut old = Connection::new(stream);
        holder
            .handshake(
                &mut old,
                image_hello(&request, &incarnation, INLINE_IMAGES_PROTOCOL_MINOR - 1),
            )
            .unwrap();
        assert!(!old.inline_images);
        let published = RemoteCodec::new().feed(&old.outbound).unwrap();
        let RemoteMessage::HelloAck(acknowledgement) = &published[0] else {
            panic!("HelloAck first: {published:?}");
        };
        assert!(
            !acknowledgement
                .capabilities
                .contains(&RemoteCapability::InlineImages)
        );
        assert!(image_anchor_keys(&published).is_empty());
        assert_eq!(
            holder
                .handle_message(
                    &mut old,
                    RemoteMessage::ImageRequest(diri_proto::remote_pty::ImageRequest {
                        request_id: 1,
                        key: "00000000.1".into(),
                        offset: 0,
                    }),
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        // A capable controller is told, sees the anchors and reads the
        // pixels back exactly, one bounded chunk at a time.
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut capable = Connection::new(stream);
        holder
            .handshake(
                &mut capable,
                image_hello(&request, &incarnation, INLINE_IMAGES_PROTOCOL_MINOR),
            )
            .unwrap();
        assert!(capable.inline_images);
        let published = RemoteCodec::new().feed(&capable.outbound).unwrap();
        let RemoteMessage::HelloAck(acknowledgement) = &published[0] else {
            panic!("HelloAck first: {published:?}");
        };
        assert!(
            acknowledgement
                .capabilities
                .contains(&RemoteCapability::InlineImages)
        );
        let keys = image_anchor_keys(&published);
        assert!(!keys.is_empty());
        let key = keys[0].clone();
        assert!(keys.iter().all(|other| *other == key));

        let mut read = Vec::new();
        while read.len() < pixels.len() {
            let chunk = read_image(&mut holder, &mut capable, &key, read.len() as u64)
                .expect("stored image");
            assert_eq!(
                chunk.format,
                diri_proto::inline_image::InlineImageFormat::Rgba
            );
            assert_eq!((chunk.width, chunk.height), (300, 300));
            assert_eq!(chunk.total, pixels.len() as u64);
            assert_eq!(chunk.offset, read.len() as u64);
            assert!(!chunk.data.is_empty());
            assert!(chunk.data.len() <= diri_proto::remote_pty::MAX_IMAGE_CHUNK_BYTES);
            read.extend_from_slice(&chunk.data);
        }
        assert_eq!(read, pixels);
        // An unknown or evicted key is a miss, not an error.
        assert_eq!(read_image(&mut holder, &mut capable, "00000000.1", 0), None);
        // The program asked for no reply (q=2), so the child got none.
        assert!(holder.pending_input.is_empty());
    }

    #[test]
    fn a_remote_program_probing_for_images_gets_its_answer_from_the_holder() {
        let temp = tempfile::tempdir().unwrap();
        let answers = temp.path().join("answers");
        // kitten's probe: a Kitty query, then primary device attributes; the
        // program reads back exactly the two answers and records them.
        let script = format!(
            "stty raw -echo; printf '\\033_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\\033\\\\\\033[c'; \
             dd bs=1 count=21 of='{}' 2>/dev/null; printf done; read -r go",
            answers.display()
        );
        let (_holder_temp, mut holder, request) =
            waiting_holder_running(&["/bin/sh", "-c", &script]);
        holder.screen = holder_screen(80, 24, false);
        let deadline = Instant::now() + Duration::from_secs(5);
        while !holder
            .screen
            .lines()
            .iter()
            .any(|line| line.contains("done"))
        {
            assert!(
                Instant::now() < deadline,
                "probe unanswered: {:?}",
                holder.screen.lines()
            );
            holder.drain_pty().unwrap();
            holder.flush_input().unwrap();
            std::thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(
            fs::read(&answers).unwrap(),
            b"\x1b_Gi=31;OK\x1b\\\x1b[?62;22c"
        );
        // A resize reports the pixel size images are placed with.
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        let incarnation = holder.state.session_incarnation.clone();
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        holder
            .handshake(
                &mut connection,
                image_hello(
                    &request,
                    &incarnation,
                    diri_proto::remote_pty::INLINE_IMAGES_PROTOCOL_MINOR,
                ),
            )
            .unwrap();
        holder
            .handle_message(
                &mut connection,
                RemoteMessage::Terminal(Frame::resize(100, 30)),
            )
            .unwrap();
        let (cell_width, cell_height) = diri_terminal_state::DEFAULT_CELL_PIXELS;
        let mut size: libc::winsize = unsafe { std::mem::zeroed() };
        let master = holder.pty_reader.as_ref().unwrap().as_raw_fd();
        // SAFETY: `master` is the live PTY master; `size` is a valid winsize.
        assert_eq!(
            unsafe { libc::ioctl(master, libc::TIOCGWINSZ, &mut size) },
            0
        );
        assert_eq!(
            (size.ws_xpixel, size.ws_ypixel),
            (100 * cell_width, 30 * cell_height)
        );
        holder.pty.kill_group(libc::SIGKILL).unwrap();
    }

    #[test]
    fn a_slow_controller_never_holds_image_reads_or_output_hostage() {
        use diri_proto::remote_pty::INLINE_IMAGES_PROTOCOL_MINOR;
        let (_temp, mut holder, request) = waiting_holder();
        initialize_auth(&holder.paths, &request.session_token).unwrap();
        holder.screen = holder_screen(80, 24, false);
        let incarnation = holder.state.session_incarnation.clone();
        let (stream, _peer) = UnixStream::pair().unwrap();
        let mut connection = Connection::new(stream);
        holder
            .handshake(
                &mut connection,
                image_hello(&request, &incarnation, INLINE_IMAGES_PROTOCOL_MINOR),
            )
            .unwrap();
        let pixels = vec![7; 64 * 64 * 4];
        holder.consume_output(&kitty_rgba(64, 64, &pixels)).unwrap();
        let key = {
            holder.connection = Some(connection);
            holder.emit_grid_delta().unwrap();
            let connection = holder.connection.as_ref().unwrap();
            let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
            image_anchor_keys(&published).remove(0)
        };
        let mut connection = holder.connection.take().unwrap();

        // A controller that stopped reading cannot queue unbounded image
        // bytes: past the outbound bound the read is refused (the Bridge is
        // closed and the Engine reconnects), and nothing is queued.
        connection.outbound.resize(MAX_OUTBOUND_BYTES + 1, 0);
        let queued = connection.outbound.len();
        assert_eq!(
            holder
                .handle_message(
                    &mut connection,
                    RemoteMessage::ImageRequest(diri_proto::remote_pty::ImageRequest {
                        request_id: 2,
                        key: key.clone(),
                        offset: 0,
                    }),
                )
                .unwrap_err()
                .kind(),
            io::ErrorKind::WouldBlock
        );
        assert_eq!(connection.outbound.len(), queued);

        // Output overflow while a large image response is queued reseeds
        // the controller with a FullSnapshot that still carries the anchor,
        // and the image stays readable: only the queued bytes were dropped.
        connection.outbound.clear();
        let _ = read_image(&mut holder, &mut connection, &key, 0).expect("stored");
        connection.outbound.resize(MAX_OUTBOUND_BYTES, 0);
        holder.connection = Some(connection);
        holder.consume_output(b"more output").unwrap();
        holder.flush_output().unwrap();
        let mut connection = holder.connection.take().expect("reseeded, not dropped");
        let published = RemoteCodec::new().feed(&connection.outbound).unwrap();
        assert!(matches!(
            &published[0],
            RemoteMessage::Error(error) if error.code == "slow_client_reseed" && !error.fatal
        ));
        assert!(
            published
                .iter()
                .any(|message| matches!(message, RemoteMessage::FullSnapshot(_)))
        );
        let keys = image_anchor_keys(&published);
        assert!(!keys.is_empty() && keys.iter().all(|other| *other == key));
        let chunk = read_image(&mut holder, &mut connection, &key, 0).expect("still stored");
        assert_eq!(chunk.data, pixels);
        assert!(
            holder.pty.try_wait().unwrap().is_none(),
            "the child is untouched"
        );
    }

    #[test]
    fn signal_allowlist_excludes_arbitrary_and_uncatchable_platform_values() {
        assert!(allowed_signal(libc::SIGINT));
        assert!(allowed_signal(libc::SIGKILL));
        assert!(!allowed_signal(0));
        assert!(!allowed_signal(999));
    }

    #[test]
    fn idempotent_launch_requires_the_live_holder_build() {
        assert!(validate_live_build_id(BUILD_ID).is_ok());
        let error = validate_live_build_id("different-build").expect_err("build mismatch");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(error.to_string().contains("different-build"));
    }
}

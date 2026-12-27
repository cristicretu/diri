package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PR WATCH REACTOR (DAEMON BACKGROUND WORKER)
//
// Runs off the daemon event loop (one worker thread with a growing virtual.Arena,
// mirroring worktree_cleanup_daemon.odin):
//   - Auto-links PRs detected in finished turn output or matched by worktree branch
//     via `gh pr list --head <branch>`.
//   - Light status sync for linked open/draft PRs (checks + review + state).
//   - Opt-in "Watch PR" auto-wake: wakes the thread once when CI checks fail or a
//     reviewer requests changes, deduplicated by head SHA + check/review ID.
//   - Stops polling once merged/closed; backs off cleanly on errors or rate limits.
// ═════════════════════════════════════════════════════════════════════════════

PRW_TICK_MIN_SECS       :: i64(15)
PRW_FIRST_POLL_SECS     :: i64(20)
PRW_SOON_SECS           :: i64(2)
PRW_WATCH_POLL_SECS     :: i64(60)
PRW_LIGHT_POLL_SECS     :: i64(180)
PRW_OLD_POLL_SECS       :: i64(30 * 60)
PRW_RECENT_SECS         :: i64(24 * 60 * 60)
PRW_MAX_AGE_SECS        :: i64(3 * 24 * 60 * 60)
PRW_BACKOFF_BASE_SECS   :: i64(60)
PRW_BACKOFF_MAX_SECS    :: i64(15 * 60)
PRW_RATE_LIMIT_SECS     :: i64(10 * 60)
PRW_MAX_TARGETS_SWEEP   :: 12
PRW_MAX_DISCOVER_QUEUE  :: 16

Prw_Target :: struct {
	thread_id:     string,
	cwd:           string,
	pr_url:        string,
	pr_branch:     string,
	discover_only: bool,
	watching:      bool,
}

Prw_Result :: struct {
	thread_id:     string,
	branch:        string, // synced local worktree branch when readable
	snap:          Pr_Watch_Snapshot,
	ok:            bool,
	discover_only: bool,
}

@(private = "file")
Prw_Job :: struct {
	arena:        virtual.Arena,
	git:          string,
	gh:           string,
	targets:      []Prw_Target,
	results:      []Prw_Result,
	now:          i64,
	rate_limited: bool,
	had_error:    bool,
	had_success:  bool,
	done:         bool, // atomic: worker finished with arena
	stop:         bool, // atomic: daemon shutting down
}

Prw_Wake_Hook :: #type proc(d: ^Daemon, thread_id: string, prompt: string)

Prw_Id_Queue :: struct {
	ids:   [PRW_MAX_DISCOVER_QUEUE][64]u8,
	lens:  [PRW_MAX_DISCOVER_QUEUE]u8,
	count: int,
}

Prw_Daemon :: struct {
	on:            bool,
	next_at:       i64,
	backoff_until: i64,
	consec_errors: int,
	discover_ids:  Prw_Id_Queue, // threads awaiting branch->PR discovery after a turn
	urgent_ids:    Prw_Id_Queue, // threads that want an immediate status read (just linked or watch enabled)
	job:           ^Prw_Job,
	wake_hook:     Prw_Wake_Hook, // nil in production; overrideable in hermetic tests
}

g_prw: Prw_Daemon

// ── Pure scheduling & backoff helpers (tested) ───────────────────────────────

// Returns true when a linked PR is due a status poll. Merged/closed PRs never poll again.
prw_poll_due :: proc(now, updated_at, polled_at: i64, watching: bool, state: Pr_State) -> bool {
	if state == .Merged || state == .Closed do return false
	if watching {
		return polled_at <= 0 || now - polled_at >= PRW_WATCH_POLL_SECS
	}
	age := now - updated_at
	if updated_at > 0 && age > PRW_MAX_AGE_SECS do return false
	interval := (updated_at > 0 && age > PRW_RECENT_SECS) ? PRW_OLD_POLL_SECS : PRW_LIGHT_POLL_SECS
	return polled_at <= 0 || now - polled_at >= interval
}

// Exponential error backoff, with a dedicated cooldown when GitHub reports rate limiting.
prw_backoff_secs :: proc(consec_errors: int, rate_limited: bool) -> i64 {
	if rate_limited do return PRW_RATE_LIMIT_SECS
	if consec_errors <= 0 do return 0
	shift := uint(min(consec_errors - 1, 5))
	return min(PRW_BACKOFF_BASE_SECS << shift, PRW_BACKOFF_MAX_SECS)
}

@(private = "file")
prw_queue_str :: proc(q: ^Prw_Id_Queue, i: int) -> string {
	return string(q.ids[i][:q.lens[i]])
}

@(private = "file")
prw_queue_add :: proc(q: ^Prw_Id_Queue, tid: string) {
	if len(tid) == 0 || len(tid) > 64 do return
	for i in 0 ..< q.count do if prw_queue_str(q, i) == tid do return
	if q.count >= PRW_MAX_DISCOVER_QUEUE {
		for i in 1 ..< q.count {
			q.ids[i - 1] = q.ids[i]
			q.lens[i - 1] = q.lens[i]
		}
		q.count -= 1
	}
	n := copy(q.ids[q.count][:], tid)
	q.lens[q.count] = u8(n)
	q.count += 1
}

@(private = "file")
prw_queue_remove :: proc(q: ^Prw_Id_Queue, tid: string) {
	for i in 0 ..< q.count {
		if prw_queue_str(q, i) == tid {
			for k in i + 1 ..< q.count {
				q.ids[k - 1] = q.ids[k]
				q.lens[k - 1] = q.lens[k]
			}
			q.count -= 1
			return
		}
	}
}

@(private = "file")
prw_queue_has :: proc(q: ^Prw_Id_Queue, tid: string) -> bool {
	for i in 0 ..< q.count do if prw_queue_str(q, i) == tid do return true
	return false
}

// ── Lifecycle ────────────────────────────────────────────────────────────────

pr_watch_daemon_boot :: proc(d: ^Daemon, home: bool) {
	g_prw.on = home
	g_prw.next_at = diri_now_unix() + PRW_FIRST_POLL_SECS
	g_prw.backoff_until = 0
	g_prw.consec_errors = 0
}

pr_watch_daemon_shutdown :: proc() {
	if j := g_prw.job; j != nil {
		sync.atomic_store_explicit(&j.stop, true, .Seq_Cst)
		for i := 0; i < 100 && !sync.atomic_load_explicit(&j.done, .Seq_Cst); i += 1 {
			time.sleep(50 * time.Millisecond)
		}
		if sync.atomic_load_explicit(&j.done, .Seq_Cst) {
			virtual.arena_destroy(&j.arena)
			free(j)
		}
	}
	g_prw.job = nil
	g_prw = {}
}

// ── Auto-link on turn finish ─────────────────────────────────────────────────

// Called from daemon_finish_job after a thread finishes a turn.
// Detects PR URLs in assistant text / steps / tool outputs immediately, and schedules a
// non-blocking worktree branch lookup when no URL was emitted.
pr_watch_on_turn_finish :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int) {
	if d == nil || th == nil || len(th.id) == 0 || th.closed_bg || th.archived do return

	linked := false
	if msg_idx >= 0 && msg_idx < len(th.messages) {
		msg := &th.messages[msg_idx]
		tool_outs := make([dynamic]string, 0, len(msg.steps), context.temp_allocator)
		for si in 0 ..< len(msg.steps) {
			if td, ok := tool_detail_get(th.id, msg_idx, si); ok {
				if len(td.output) > 0 do append(&tool_outs, td.output)
			}
		}
		if m, found := pr_detect_from_turn_output(msg.text, msg.steps[:], tool_outs[:], context.temp_allocator); found {
			// Created PRs always link/update; plain mentioned PRs link only when the thread has no PR yet.
			if m.created || !pr_link_has(&th.pr) {
				if pr_link_bind(&th.pr, m.number, m.url) {
					linked = true
				}
				prw_queue_add(&g_prw.urgent_ids, th.id)
				g_prw.next_at = min(g_prw.next_at, diri_now_unix() + PRW_SOON_SECS)
			}
		}
	}

	// If the thread has a local directory (worktree or checkout) and no PR URL was found (or it
	// has a linked PR whose head may have been pushed to in this turn), schedule a fast background check.
	if len(th.cwd) > 0 && len(th.host) == 0 {
		if pr_link_has(&th.pr) && pr_link_is_active(&th.pr) {
			prw_queue_add(&g_prw.urgent_ids, th.id)
			g_prw.next_at = min(g_prw.next_at, diri_now_unix() + PRW_SOON_SECS)
		} else if !linked && !pr_link_has(&th.pr) {
			prw_queue_add(&g_prw.discover_ids, th.id)
			g_prw.next_at = min(g_prw.next_at, diri_now_unix() + PRW_SOON_SECS)
		}
	}
}

// ── Daemon client ops (`pr_watch_set`, `pr_link`, `pr_watch_poll_now`) ───────

pr_watch_daemon_op :: proc(d: ^Daemon, fd: i32, op: string, obj: json.Object) {
	tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
	if len(tid) == 0 do return
	tidx := store_find_thread(&d.state, tid)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	now := diri_now_unix()

	switch op {
	case "pr_watch_set":
		want := json_obj_bool(obj, "watch", false)
		// Never enable watch on a PR already known to be merged or closed.
		if want && pr_link_has(&th.pr) && !pr_link_is_active(&th.pr) {
			want = false
		}
		if th.pr.watch != want {
			th.pr.watch = want
			// Reset wake counter when re-enabling watch so a fresh toggle gets a clean budget.
			if want do th.pr.watch_wake_count = 0
			daemon_save_soon(d)
			daemon_broadcast_state(d)
		}
		if want && pr_link_has(&th.pr) {
			prw_queue_add(&g_prw.urgent_ids, th.id)
			g_prw.next_at = min(g_prw.next_at, now + PRW_SOON_SECS)
		}

	case "pr_link":
		num := json_obj_int(obj, "pr_number", 0)
		url := strings.trim_space(json_obj_str(obj, "pr_url", ""))
		branch := strings.trim_space(json_obj_str(obj, "pr_branch", ""))
		if num <= 0 && len(url) > 0 {
			if m, at, _ := pr_extract_url_from_line(url, 0, context.temp_allocator); at >= 0 {
				num = m.number
				url = m.url
			}
		}
		if num > 0 && len(url) > 0 {
			if pr_link_bind(&th.pr, num, url, branch) {
				daemon_save_soon(d)
				daemon_broadcast_state(d)
			}
			prw_queue_add(&g_prw.urgent_ids, th.id)
			g_prw.next_at = min(g_prw.next_at, now + PRW_SOON_SECS)
		}

	case "pr_watch_poll_now":
		if pr_link_has(&th.pr) {
			prw_queue_add(&g_prw.urgent_ids, th.id)
			g_prw.next_at = min(g_prw.next_at, now + PRW_SOON_SECS)
		}
	}
}

// ── Background worker tick & sweep ───────────────────────────────────────────

pr_watch_daemon_tick :: proc(d: ^Daemon) {
	if !g_prw.on do return
	if j := g_prw.job; j != nil {
		if !sync.atomic_load_explicit(&j.done, .Seq_Cst) do return
		prw_take(d, j)
	}
	now := diri_now_unix()
	if now < g_prw.next_at || now < g_prw.backoff_until do return
	g_prw.next_at = now + PRW_TICK_MIN_SECS
	prw_start(d, now)
}

@(private = "file")
prw_thread_can_wake :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if th == nil || th.archived || th.closed_bg do return false
	if th.limit.resume_at > 0 || th.auto.at > 0 do return false
	if len(th.pending_ask.id) > 0 || len(th.pending_ask.questions) > 0 do return false
	if len(th.tool_approvals) > 0 do return false
	return true
}

@(private = "file")
prw_default_wake :: proc(d: ^Daemon, thread_id: string, prompt: string) {
	tidx := store_find_thread(&d.state, thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	spec := chat_spec(th)
	spec.modes = th.claude_modes
	spec.speed = th.speed
	cwd := strings.clone(th.cwd, context.temp_allocator)
	_ = daemon_submit(d, tidx, spec, prompt, cwd, nil, steer = false, is_new = false, by = "")
}

// Applies a batch of poll/discovery results on the daemon thread (pure of I/O except wake delivery).
// Exported for hermetic daemon-level unit tests.
prw_apply_results :: proc(d: ^Daemon, results: []Prw_Result, now: i64, rate_limited, had_error, had_success: bool) -> (wakes: int) {
	// Update rate-limit / error backoff state cleanly.
	if rate_limited {
		g_prw.consec_errors += 1
		g_prw.backoff_until = now + prw_backoff_secs(g_prw.consec_errors, true)
	} else if had_success {
		g_prw.consec_errors = 0
		g_prw.backoff_until = 0
	} else if had_error {
		g_prw.consec_errors += 1
		g_prw.backoff_until = now + prw_backoff_secs(g_prw.consec_errors, false)
	}

	any_changed := false
	any_merged := false
	Pending_Wake :: struct {
		thread_id: string,
		prompt:    string,
	}
	pending_wakes := make([dynamic]Pending_Wake, 0, 4, context.temp_allocator)

	for &res in results {
		prw_queue_remove(&g_prw.urgent_ids, res.thread_id)
		if res.discover_only do prw_queue_remove(&g_prw.discover_ids, res.thread_id)

		tidx := store_find_thread(&d.state, res.thread_id)
		if tidx < 0 do continue
		th := &d.state.threads[tidx]

		// Sync current worktree branch (WorktreeBranchSync) even if no PR matched yet.
		if len(res.branch) > 0 && th.pr.branch != res.branch {
			delete(th.pr.branch)
			th.pr.branch = strings.clone(res.branch)
			if pr_link_has(&th.pr) do any_changed = true
		}
		if !res.ok do continue

		// Discovery only links open/draft PRs automatically (don't retroactively attach old merged PRs).
		if res.discover_only && !pr_link_has(&th.pr) && res.snap.state != .Open && res.snap.state != .Draft {
			continue
		}

		can_wake := prw_thread_can_wake(d, th)
		dec := pr_watch_evaluate(&th.pr, res.snap, now, can_wake = can_wake, allocator = context.temp_allocator)
		if dec.changed do any_changed = true
		if dec.merged_now do any_merged = true
		if dec.should_wake && len(dec.wake_prompt) > 0 {
			append(&pending_wakes, Pending_Wake{
				thread_id = strings.clone(th.id, context.temp_allocator),
				prompt    = dec.wake_prompt,
			})
		}
	}

	if any_merged && g_wtc.on {
		g_wtc.next_at = min(g_wtc.next_at, now + WTC_SOON_SECS)
	}
	if any_changed {
		daemon_save_soon(d)
		daemon_broadcast_state(d)
	}

	for pw in pending_wakes {
		wakes += 1
		if g_prw.wake_hook != nil {
			g_prw.wake_hook(d, pw.thread_id, pw.prompt)
		} else {
			prw_default_wake(d, pw.thread_id, pw.prompt)
		}
	}
	return wakes
}

@(private = "file")
prw_start :: proc(d: ^Daemon, now: i64) {
	gh := workspace_find_bin("gh")
	if len(gh) == 0 do return
	git := workspace_find_bin("git")

	// Gather due targets without allocating on the heap until we know there is work.
	picked := make([dynamic]int, 0, PRW_MAX_TARGETS_SWEEP, context.temp_allocator)
	picked_discover := make([dynamic]bool, 0, PRW_MAX_TARGETS_SWEEP, context.temp_allocator)

	// Priority 1: urgent linked PRs (just created/linked, or Watch PR just enabled) and watched PRs due.
	for &th, i in d.state.threads {
		if len(picked) >= PRW_MAX_TARGETS_SWEEP do break
		if th.archived || th.closed_bg || !pr_link_has(&th.pr) || !pr_link_is_active(&th.pr) do continue
		urgent := prw_queue_has(&g_prw.urgent_ids, th.id)
		if !urgent && !th.pr.watch do continue
		if urgent || prw_poll_due(now, th.updated_at, th.pr.polled_at, th.pr.watch, th.pr.state) {
			append(&picked, i)
			append(&picked_discover, false)
		}
	}

	// Priority 2: unwatched open/draft PRs due for light status sync.
	for &th, i in d.state.threads {
		if len(picked) >= PRW_MAX_TARGETS_SWEEP do break
		if th.archived || th.closed_bg || !pr_link_has(&th.pr) || !pr_link_is_active(&th.pr) || th.pr.watch do continue
		if prw_queue_has(&g_prw.urgent_ids, th.id) do continue
		if prw_poll_due(now, th.updated_at, th.pr.polled_at, false, th.pr.state) {
			append(&picked, i)
			append(&picked_discover, false)
		}
	}

	// Priority 3: threads queued for branch->PR discovery after a turn finished.
	for qi in 0 ..< g_prw.discover_ids.count {
		if len(picked) >= PRW_MAX_TARGETS_SWEEP do break
		did := prw_queue_str(&g_prw.discover_ids, qi)
		tidx := store_find_thread(&d.state, did)
		if tidx < 0 do continue
		th := &d.state.threads[tidx]
		if th.archived || th.closed_bg || pr_link_has(&th.pr) || len(th.cwd) == 0 || len(th.host) > 0 do continue
		append(&picked, tidx)
		append(&picked_discover, true)
	}

	if len(picked) == 0 do return

	j := new(Prw_Job)
	if virtual.arena_init_growing(&j.arena) != nil {
		free(j)
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.git = strings.clone(git, a)
	j.gh = strings.clone(gh, a)
	j.now = now
	j.targets = make([]Prw_Target, len(picked), a)
	j.results = make([]Prw_Result, len(picked), a)
	for tidx, k in picked {
		th := &d.state.threads[tidx]
		j.targets[k] = Prw_Target{
			thread_id     = strings.clone(th.id, a),
			cwd           = strings.clone(th.cwd, a),
			pr_url        = strings.clone(th.pr.url, a),
			pr_branch     = strings.clone(th.pr.branch, a),
			discover_only = picked_discover[k],
			watching      = th.pr.watch,
		}
		j.results[k] = Prw_Result{
			thread_id     = j.targets[k].thread_id,
			discover_only = picked_discover[k],
		}
	}

	g_prw.job = j
	if thread.create_and_start_with_poly_data(j, prw_worker, init_context = runtime.default_context(), self_cleanup = true) == nil {
		g_prw.job = nil
		virtual.arena_destroy(&j.arena)
		free(j)
	}
}

@(private = "file")
prw_read_git_branch :: proc(git, cwd: string, allocator: runtime.Allocator) -> (branch: string, is_default: bool) {
	if len(git) == 0 || len(cwd) == 0 || !os.is_dir(cwd) do return "", false
	st, so, _, err := proc_exec(os.Process_Desc{
		command = {git, "--no-optional-locks", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"},
	}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return "", false
	br := strings.trim_space(string(so))
	if len(br) == 0 || br == "HEAD" do return "", false
	def := br == "main" || br == "master"
	if !def {
		sst, sso, _, serr := proc_exec(os.Process_Desc{
			command = {git, "--no-optional-locks", "-C", cwd, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"},
		}, context.temp_allocator)
		if serr == nil && sst.exited && sst.exit_code == 0 {
			sym := strings.trim_space(string(sso))
			if sl := strings.index_byte(sym, '/'); sl >= 0 do sym = sym[sl + 1:]
			if len(sym) > 0 && br == sym do def = true
		}
	}
	return strings.clone(br, allocator), def
}

@(private = "file")
prw_worker :: proc(j: ^Prw_Job) {
	a := virtual.arena_allocator(&j.arena)
	context.allocator = a
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store_explicit(&j.done, true, .Seq_Cst)
	}

	// Cache `gh pr view` results by URL within this sweep so shared PRs only spend 1 API call.
	Cached_View :: struct {
		snap: Pr_Watch_Snapshot,
		ok:   bool,
	}
	url_cache := make(map[string]Cached_View, len(j.targets), context.temp_allocator)

	for &t, i in j.targets {
		if sync.atomic_load_explicit(&j.stop, .Seq_Cst) do break
		res := &j.results[i]

		// Sync worktree branch if local directory exists.
		br, is_def := prw_read_git_branch(j.git, t.cwd, a)
		if len(br) > 0 do res.branch = br

		if t.discover_only {
			if len(br) == 0 || is_def do continue
			st, so, se, err := proc_exec(os.Process_Desc{
				working_dir = t.cwd,
				command     = {j.gh, "pr", "list", "--head", br, "--state", "all", "--limit", "5", "--json", PRW_GH_FIELDS},
			}, context.temp_allocator)
			if err != nil || !st.exited || st.exit_code != 0 {
				if pr_watch_is_rate_limited(string(se)) {
					j.rate_limited = true
					break
				}
				j.had_error = true
				continue
			}
			j.had_success = true
			if snap, pok := pr_watch_parse_gh_list(string(so), a); pok {
				res.snap = snap
				res.ok = true
			}
			continue
		}

		if len(t.pr_url) == 0 do continue
		if cached, has := url_cache[t.pr_url]; has {
			res.snap = cached.snap
			res.ok = cached.ok
			continue
		}

		dir := (len(t.cwd) > 0 && os.is_dir(t.cwd)) ? t.cwd : ""
		st, so, se, err := proc_exec(os.Process_Desc{
			working_dir = dir,
			command     = {j.gh, "pr", "view", t.pr_url, "--json", PRW_GH_FIELDS},
		}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 {
			if pr_watch_is_rate_limited(string(se)) {
				j.rate_limited = true
				break
			}
			j.had_error = true
			url_cache[t.pr_url] = {}
			continue
		}
		j.had_success = true
		if snap, pok := pr_watch_parse_gh_view(string(so), a); pok {
			res.snap = snap
			res.ok = true
			url_cache[t.pr_url] = Cached_View{snap = snap, ok = true}
		} else {
			url_cache[t.pr_url] = {}
		}
	}
}

@(private = "file")
prw_take :: proc(d: ^Daemon, j: ^Prw_Job) {
	g_prw.job = nil
	defer {
		virtual.arena_destroy(&j.arena)
		free(j)
	}
	_ = prw_apply_results(d, j.results, j.now, j.rate_limited, j.had_error, j.had_success)
}

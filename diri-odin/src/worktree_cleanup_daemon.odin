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

// Worktree cleanup in the daemon (worktree_cleanup.odin has the rules). Only the home daemon
// sweeps: a test or second daemon doesn't know the person's sessions. The loop pays one clock
// read per turn; the sweep (git, gh, disk) runs on its own thread, one at a time.

WTC_SWEEP_SECS :: 60 * 60
WTC_FIRST_SWEEP_SECS :: 5 * 60 // not while everything is starting
WTC_SOON_SECS :: 10            // after a rule changed or a pull request merged
WTC_REMOVED_KEEP :: 20

@(private = "file")
Wtc_Job :: struct {
	arena: virtual.Arena, // the input and the answer; one thread uses it at a time
	in_:   Wtc_Input,
	out:   [dynamic]Wtc_Item,
	done:  bool, // atomic: the worker is finished with the arena
	stop:  bool, // atomic: the daemon is quitting
}

Wtc_Daemon :: struct {
	on:       bool,
	config:   Wtc_Config,
	items:    [dynamic]Wtc_Item, // the last sweep's verdicts
	removed:  [dynamic]Wtc_Item, // the latest removals, newest last
	swept_at: i64,
	next_at:  i64,
	job:      ^Wtc_Job,
}

g_wtc: Wtc_Daemon

wtc_config_path :: proc() -> string {return fmt.tprintf("%s/worktree-cleanup.json", diri_data_dir(context.temp_allocator))}
wtc_log_path :: proc() -> string {return fmt.tprintf("%s/worktree-cleanup.log", diri_data_dir(context.temp_allocator))}

// The folders Diri makes worktrees in (checkout.odin, phone_spawn.odin).
wtc_roots :: proc(allocator := context.temp_allocator) -> []string {
	a := fmt.aprintf("%s/worktrees", diri_data_dir(context.temp_allocator), allocator = allocator)
	b := fmt.aprintf("%s/worktrees", phone_data_dir(context.temp_allocator), allocator = allocator)
	out := make([]string, a == b ? 1 : 2, allocator)
	out[0] = a
	if a != b do out[1] = b
	return out
}

wtc_daemon_boot :: proc(d: ^Daemon, home: bool) {
	g_wtc.on = home
	g_wtc.config.rules = WTC_DEFAULT_RULES
	if raw, err := os.read_entire_file_from_path(wtc_config_path(), context.temp_allocator); err == nil {
		wtc_config_parse(string(raw), &g_wtc.config)
	}
	g_wtc.next_at = diri_now_unix() + WTC_FIRST_SWEEP_SECS
}

wtc_daemon_shutdown :: proc() {
	if j := g_wtc.job; j != nil {
		// Let a removal in progress finish (git deletes the folder before its records), then go.
		sync.atomic_store(&j.stop, true)
		for i := 0; i < 200 && !sync.atomic_load_explicit(&j.done, .Acquire); i += 1 do time.sleep(50 * time.Millisecond)
		if sync.atomic_load_explicit(&j.done, .Acquire) {
			virtual.arena_destroy(&j.arena)
			free(j)
		} // still running after 10 s: it keeps its memory, the process is ending
	}
	g_wtc.job = nil
	for &it in g_wtc.items do wtc_item_destroy(&it)
	for &it in g_wtc.removed do wtc_item_destroy(&it)
	delete(g_wtc.items)
	delete(g_wtc.removed)
	wtc_config_destroy(&g_wtc.config)
	g_wtc = {}
}

// Pure scheduling step for periodic worktree sweeps: returns true and advances `next_at` when due.
wtc_daemon_due_at :: proc(w: ^Wtc_Daemon, now: i64) -> bool {
	if !w.on || w.job != nil do return false
	if now < w.next_at do return false
	w.next_at = now + WTC_SWEEP_SECS
	return true
}

wtc_daemon_schedule_soon_at :: proc(w: ^Wtc_Daemon, now: i64) {
	w.next_at = min(w.next_at, now + WTC_SOON_SECS)
}

// Once per loop turn.
wtc_daemon_tick :: proc(d: ^Daemon) {
	if !g_wtc.on do return
	if j := g_wtc.job; j != nil {
		if !sync.atomic_load_explicit(&j.done, .Acquire) do return
		wtc_take(d, j)
	}
	now := diri_now_unix()
	if !wtc_daemon_due_at(&g_wtc, now) do return
	wtc_start(d, now)
}

// The sessions as the sweep needs them: where each works, and whether it is busy.
wtc_daemon_sessions :: proc(d: ^Daemon, allocator: runtime.Allocator) -> (out: [dynamic]Wtc_Session, terms_known: bool) {
	out = make([dynamic]Wtc_Session, 0, len(d.state.threads) + 16, allocator)
	for &th in d.state.threads {
		if len(th.cwd) == 0 do continue
		busy := ""
		switch {
		case th.running || th.background || daemon_find_job(d, th.id) >= 0: busy = "its agent is working"
		case len(th.pending_ask.id) > 0 || len(th.pending_ask.questions) > 0: busy = "its agent is waiting for an answer"
		case len(th.tool_approvals) > 0: busy = "its agent is waiting for an approval"
		case len(th.queued) > 0: busy = "it has queued messages"
		case th.limit.resume_at > 0 || th.auto.at > 0: busy = "its agent continues soon"
		}
		append(&out, Wtc_Session{cwd = strings.clone(th.cwd, allocator), busy = strings.clone(busy, allocator), active_at = th.updated_at})
	}
	ev := fam_published() // term_family.odin: "" while the terminal service hasn't said anything
	if len(ev) == 0 do return out, false
	v, err := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	if err != .None do return out, false
	o, _ := v.(json.Object)
	arr, ok := o["terms"].(json.Array)
	if !ok do return out, false
	for item in arr {
		t := item.(json.Object) or_continue
		cwd := json_obj_str(t, "cwd", "")
		if len(cwd) == 0 do continue
		status := json_obj_str(t, "status", "")
		busy := ""
		switch {
		case status == "needs_input": busy = "its agent is waiting for an answer"
		case status == "working" || json_obj_bool(t, "busy", false): busy = "its agent is working"
		case json_obj_int(t, "queued", 0) > 0: busy = "it has queued messages"
		}
		append(&out, Wtc_Session{
			cwd = strings.clone(cwd, allocator),
			busy = strings.clone(busy, allocator),
			ended = status == "ended",
			active_at = json_obj_i64(t, "active_at", 0),
		})
	}
	return out, true
}

@(private = "file")
wtc_start :: proc(d: ^Daemon, now: i64) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return
	j := new(Wtc_Job)
	if virtual.arena_init_growing(&j.arena) != nil {
		free(j)
		return
	}
	a := virtual.arena_allocator(&j.arena)
	sessions, known := wtc_daemon_sessions(d, a)
	projects := make([]string, len(d.state.groups), a)
	for g, i in d.state.groups do projects[i] = strings.clone(g.path, a)
	j.in_ = Wtc_Input{
		roots          = wtc_roots(a),
		sessions       = sessions[:],
		sessions_known = known,
		projects       = projects,
		config         = wtc_config_clone(&g_wtc.config, a),
		now            = now,
		git            = strings.clone(git, a),
		pr_lookup      = wtc_gh_lookup,
		cwds           = wtc_process_cwds,
		remove         = true,
		log_path       = fmt.aprintf("%s", wtc_log_path(), allocator = a),
		stop           = &j.stop,
	}
	g_wtc.job = j
	if thread.create_and_start_with_poly_data(j, wtc_worker, init_context = runtime.default_context(), self_cleanup = true) == nil {
		g_wtc.job = nil
		virtual.arena_destroy(&j.arena)
		free(j)
	}
}

@(private = "file")
wtc_worker :: proc(j: ^Wtc_Job) {
	context.allocator = virtual.arena_allocator(&j.arena)
	j.out = wtc_sweep(&j.in_, context.allocator)
	free_all(context.temp_allocator)
	sync.atomic_store_explicit(&j.done, true, .Release)
}

@(private = "file")
wtc_clone_item :: proc(it: Wtc_Item) -> Wtc_Item {
	return Wtc_Item{
		path = strings.clone(it.path), project = strings.clone(it.project), branch = strings.clone(it.branch),
		reason = strings.clone(it.reason), removed = it.removed, at = it.at,
	}
}

@(private = "file")
wtc_take :: proc(d: ^Daemon, j: ^Wtc_Job) {
	g_wtc.job = nil
	defer {
		virtual.arena_destroy(&j.arena)
		free(j)
	}
	for &it in g_wtc.items do wtc_item_destroy(&it)
	clear(&g_wtc.items)
	removed := 0
	for it in j.out {
		if !it.removed {
			append(&g_wtc.items, wtc_clone_item(it))
			continue
		}
		removed += 1 // logged by the sweep as it went
		if len(g_wtc.removed) >= WTC_REMOVED_KEEP {
			wtc_item_destroy(&g_wtc.removed[0])
			ordered_remove(&g_wtc.removed, 0)
		}
		append(&g_wtc.removed, wtc_clone_item(it))
	}
	g_wtc.swept_at = j.in_.now
	if removed > 0 do dlog("worktree cleanup: removed %d (worktree-cleanup.log)", removed)
	wtc_tell_apps(d)
}

wtc_state_event :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"wtc_state","config":`)
	wtc_config_write(&sb, &g_wtc.config)
	fmt.sbprintf(&sb, `,"on":%v,"swept_at":%d,"items":[`, g_wtc.on, g_wtc.swept_at)
	write_item :: proc(sb: ^strings.Builder, it: Wtc_Item) {
		strings.write_string(sb, `{"path":`)
		json_write_str(sb, it.path)
		strings.write_string(sb, `,"project":`)
		json_write_str(sb, it.project)
		strings.write_string(sb, `,"branch":`)
		json_write_str(sb, it.branch)
		strings.write_string(sb, `,"reason":`)
		json_write_str(sb, it.reason)
		fmt.sbprintf(sb, `,"at":%d}}`, it.at)
	}
	for it, i in g_wtc.items {
		if i > 0 do strings.write_byte(&sb, ',')
		write_item(&sb, it)
	}
	strings.write_string(&sb, `],"removed":[`)
	#reverse for it, i in g_wtc.removed {
		if i < len(g_wtc.removed) - 1 do strings.write_byte(&sb, ',')
		write_item(&sb, it)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
wtc_tell_apps :: proc(d: ^Daemon) {
	ev := wtc_state_event()
	for &c in d.clients do if c.is_app do _ = daemon_send_line(c.fd, ev)
}

@(private = "file")
wtc_save_config :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	wtc_config_write(&sb, &g_wtc.config)
	path := wtc_config_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb), os.Permissions{.Read_User, .Write_User}) == nil {
		_ = os.rename(tmp, path)
	}
}

// wtc_get: the state. wtc_set {project?, rules | reset}: change rules, sweep soon. wtc_sweep: soon.
wtc_daemon_op :: proc(d: ^Daemon, fd: i32, op: string, obj: json.Object) {
	soon :: proc() {wtc_daemon_schedule_soon_at(&g_wtc, diri_now_unix())}
	switch op {
	case "wtc_get":
		_ = daemon_send_line(fd, wtc_state_event())
	case "wtc_set":
		project := json_obj_str(obj, "project", "")
		if json_obj_bool(obj, "reset", false) {
			wtc_config_reset(&g_wtc.config, project)
		} else if ro, ok := obj["rules"].(json.Object); ok {
			cur, _ := wtc_rules_for(&g_wtc.config, project)
			wtc_config_set(&g_wtc.config, project, wtc_rules_from_json(ro, cur))
		}
		wtc_save_config()
		wtc_tell_apps(d)
		soon()
	case "wtc_sweep":
		soon()
	}
}

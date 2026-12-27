package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PER-SESSION PROCESS RESOURCE MONITOR
//
// Samples resident memory (RSS / physical footprint), CPU%, and process count
// for every running local agent job's process subtree on a low-frequency
// background thread (~3 s). The daemon event loop never blocks on OS process
// inspection: it reads one atomic boolean per tick.
//
// Runaway thresholds (matching quiet, anti-slop alerting):
//   - RSS >= 2 GiB (immediate)
//   - CPU >= 250% sustained for >= 3 consecutive samples (~9 s)
//
// Exposes live snapshots on:
//   - daemon_status (CLI / `diri doctor`)
//   - Store_Thread transient fields (never written to state.json)
//   - lightweight `{"ev":"proc_resources","threads":[...]}` broadcasts to app clients
// ═════════════════════════════════════════════════════════════════════════════

PROC_RES_SAMPLE_INTERVAL_MS :: i64(3000)
PROC_RES_RSS_RUNAWAY_BYTES  :: u64(2 * 1024 * 1024 * 1024) // 2 GiB
PROC_RES_CPU_RUNAWAY_PCT    :: f32(250.0)                  // 2.5 full cores sustained
PROC_RES_CPU_RUNAWAY_STREAK :: int(3)                      // ~9 seconds consecutive
PROC_RES_MAX_JOBS           :: 128

when NATIVE_PLATFORM {
	foreign import proc_res_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign proc_res_lib {
		diri_proc_tree_sample :: proc(
			root_pids: [^]i32,
			count: i32,
			out_rss_bytes: [^]u64,
			out_cpu_ns: [^]u64,
			out_proc_count: [^]i32,
		) -> i32 ---
		diri_tcp_probe :: proc(host: cstring, port: i32, timeout_ms: i32) -> i32 ---
	}
} else {
	diri_proc_tree_sample :: proc(
		root_pids: [^]i32,
		count: i32,
		out_rss_bytes: [^]u64,
		out_cpu_ns: [^]u64,
		out_proc_count: [^]i32,
	) -> i32 {
		_ = root_pids; _ = count; _ = out_rss_bytes; _ = out_cpu_ns; _ = out_proc_count
		return 0
	}
	diri_tcp_probe :: proc(host: cstring, port: i32, timeout_ms: i32) -> i32 {
		_ = host; _ = port; _ = timeout_ms
		return 0
	}
}

Proc_Runaway_Reason :: enum u8 {
	None = 0,
	Rss  = 1,
	Cpu  = 2,
	Both = 3,
}

Proc_Res_Sample :: struct {
	rss_bytes:     u64,
	cpu_pct:       f32,
	peak_rss:      u64,
	peak_cpu_pct:  f32,
	proc_count:    i32,
	pid:           i32,
	runaway:       bool,
	runaway_kind:  Proc_Runaway_Reason,
}

// Per-thread tracker retained in the daemon across consecutive samples.
Proc_Res_Entry :: struct {
	thread_id:       string,
	pid:             i32,
	rss_bytes:       u64,
	peak_rss:        u64,
	cpu_ns:          u64,
	cpu_pct:         f32,
	peak_cpu_pct:    f32,
	proc_count:      i32,
	sample_ms:       i64,
	has_prev_cpu:    bool,
	high_cpu_streak: int,
	runaway:         bool,
	runaway_kind:    Proc_Runaway_Reason,
}

Proc_Res_Raw :: struct {
	thread_id:  string,
	pid:        i32,
	rss_bytes:  u64,
	cpu_ns:     u64,
	proc_count: i32,
	cpu_pct:    f32,  // non-negative only when filled by `ps` fallback
	from_ps:    bool,
}

@(private = "file")
Proc_Res_Worker :: struct {
	items:     [dynamic]Proc_Res_Raw,
	sample_ms: i64,
	done:      bool, // atomic release/acquire
}

Proc_Res_Daemon :: struct {
	entries:        [dynamic]Proc_Res_Entry,
	worker:         ^Proc_Res_Worker,
	last_sample_ms: i64,
	had_active:     bool,
}

// ── Pure aggregation & runaway logic (hermetically tested) ───────────────────

proc_res_runaway_reason :: proc(rss_bytes: u64, high_cpu_streak: int) -> Proc_Runaway_Reason {
	high_rss := rss_bytes >= PROC_RES_RSS_RUNAWAY_BYTES
	high_cpu := high_cpu_streak >= PROC_RES_CPU_RUNAWAY_STREAK
	if high_rss && high_cpu do return .Both
	if high_rss do return .Rss
	if high_cpu do return .Cpu
	return .None
}

// Updates a single tracked entry with a new raw sample at `now_ms`.
// Handles PID changes (resets baseline), child-exit cumulative CPU dips (guards against u64 underflow),
// peak tracking, and sustained CPU runaway streak counting.
proc_res_apply_raw :: proc(e: ^Proc_Res_Entry, raw: Proc_Res_Raw, now_ms: i64) {
	if e.pid != raw.pid {
		e.pid = raw.pid
		e.has_prev_cpu = false
		e.cpu_ns = 0
		e.cpu_pct = 0
		e.high_cpu_streak = 0
		e.sample_ms = 0
	}

	cpu_pct: f32 = 0
	if raw.from_ps {
		cpu_pct = max(f32(0), raw.cpu_pct)
	} else if e.has_prev_cpu && now_ms > e.sample_ms {
		dt_ns := u64(now_ms - e.sample_ms) * 1_000_000
		if dt_ns > 0 && raw.cpu_ns >= e.cpu_ns {
			dcpu := raw.cpu_ns - e.cpu_ns
			cpu_pct = f32((f64(dcpu) * 100.0) / f64(dt_ns))
		}
	}

	// Clamp absurd transient glitches (e.g. clock jump) while allowing multi-core builds up to 6400%.
	if math.is_nan(cpu_pct) || math.is_inf(cpu_pct) || cpu_pct < 0 {
		cpu_pct = 0
	} else if cpu_pct > 6400.0 {
		cpu_pct = 6400.0
	}

	e.rss_bytes = raw.rss_bytes
	if raw.rss_bytes > e.peak_rss do e.peak_rss = raw.rss_bytes
	e.cpu_pct = cpu_pct
	if cpu_pct > e.peak_cpu_pct do e.peak_cpu_pct = cpu_pct
	e.proc_count = raw.proc_count
	e.sample_ms = now_ms
	if !raw.from_ps {
		e.cpu_ns = raw.cpu_ns
		e.has_prev_cpu = true
	}

	if cpu_pct >= PROC_RES_CPU_RUNAWAY_PCT {
		e.high_cpu_streak += 1
	} else {
		e.high_cpu_streak = 0
	}
	e.runaway_kind = proc_res_runaway_reason(e.rss_bytes, e.high_cpu_streak)
	e.runaway = e.runaway_kind != .None
}

// Reconciles `entries` against the latest batch of raw samples:
// updates existing entries, adds new ones, and removes threads that are no longer running.
proc_res_reconcile :: proc(entries: ^[dynamic]Proc_Res_Entry, raws: []Proc_Res_Raw, now_ms: i64) {
	// Mark and update / insert.
	seen := make([]bool, len(entries), context.temp_allocator)
	for raw in raws {
		if raw.proc_count <= 0 && raw.rss_bytes == 0 do continue
		found := -1
		for &e, i in entries {
			if e.thread_id == raw.thread_id {
				found = i
				break
			}
		}
		if found >= 0 {
			seen[found] = true
			proc_res_apply_raw(&entries[found], raw, now_ms)
		} else {
			ne := Proc_Res_Entry{
				thread_id = strings.clone(raw.thread_id),
			}
			proc_res_apply_raw(&ne, raw, now_ms)
			append(entries, ne)
		}
	}

	// Prune entries that were not in the active batch.
	i := 0
	orig_n := len(seen)
	for i < orig_n {
		if !seen[i] {
			delete(entries[i].thread_id)
			ordered_remove(entries, i)
			// Shift seen slice indices accordingly.
			for k := i; k + 1 < orig_n; k += 1 do seen[k] = seen[k + 1]
			orig_n -= 1
		} else {
			i += 1
		}
	}
}

proc_res_find :: proc(entries: []Proc_Res_Entry, thread_id: string) -> ^Proc_Res_Entry {
	for &e in entries {
		if e.thread_id == thread_id do return &e
	}
	return nil
}

// ── `ps` fallback parser (when libproc/procfs returns 0 for an alive PID) ────

// Parses `ps -axo pid=,ppid=,rss=,%cpu=` output and aggregates the subtree rooted at `root_pid`.
// `rss` in `ps` output is in KiB.
proc_res_parse_ps_tree :: proc(ps_output: string, root_pid: i32) -> (rss_bytes: u64, cpu_pct: f32, proc_count: i32) {
	if root_pid <= 1 || len(ps_output) == 0 do return 0, 0, 0
	Row :: struct {
		pid:  i32,
		ppid: i32,
		rss:  u64,
		cpu:  f32,
	}
	rows := make([dynamic]Row, 0, 64, context.temp_allocator)
	rest := ps_output
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 4 do continue
		p, pok := strconv.parse_int(f[0])
		pp, ppok := strconv.parse_int(f[1])
		rk, rkok := strconv.parse_u64(f[2])
		cp, cpok := strconv.parse_f64(f[3])
		if !pok || !ppok || !rkok || !cpok || p <= 1 do continue
		append(&rows, Row{
			pid  = i32(p),
			ppid = i32(pp),
			rss  = rk * 1024,
			cpu  = f32(max(0.0, cp)),
		})
	}
	if len(rows) == 0 do return 0, 0, 0

	visited := make([]bool, len(rows), context.temp_allocator)
	queue := make([dynamic]i32, 0, 16, context.temp_allocator)
	root_idx := -1
	for r, i in rows {
		if r.pid == root_pid {
			root_idx = i
			break
		}
	}
	if root_idx < 0 do return 0, 0, 0
	visited[root_idx] = true
	append(&queue, i32(root_idx))
	qh := 0
	for qh < len(queue) {
		idx := int(queue[qh])
		qh += 1
		r := rows[idx]
		rss_bytes += r.rss
		cpu_pct += r.cpu
		proc_count += 1
		for c, ci in rows {
			if !visited[ci] && c.ppid == r.pid {
				visited[ci] = true
				append(&queue, i32(ci))
			}
		}
	}
	return rss_bytes, cpu_pct, proc_count
}

// ── Formatting helpers (plain, human-readable, anti-slop) ────────────────────

proc_res_format_bytes :: proc(bytes: u64, buf: []u8) -> string {
	kib :: u64(1024)
	mib :: u64(1024 * 1024)
	gib :: u64(1024 * 1024 * 1024)
	if bytes >= gib {
		return fmt.bprintf(buf, "%.1f GB", f64(bytes) / f64(gib))
	}
	if bytes >= mib {
		mb := (bytes + mib / 2) / mib
		if mb < 1 do mb = 1
		return fmt.bprintf(buf, "%d MB", mb)
	}
	if bytes >= kib {
		kb := (bytes + kib / 2) / kib
		return fmt.bprintf(buf, "%d KB", kb)
	}
	return fmt.bprintf(buf, "%d B", bytes)
}

// Compact summary for the workspace inspector row, e.g. "342 MB · 18% CPU" or "128 MB".
proc_res_format_summary :: proc(rss_bytes: u64, cpu_pct: f32, buf: []u8) -> string {
	mbuf: [32]u8
	mstr := proc_res_format_bytes(rss_bytes, mbuf[:])
	cpu_i := int(math.round(f64(max(f32(0), cpu_pct))))
	if cpu_i > 0 {
		return fmt.bprintf(buf, "%s · %d%% CPU", mstr, cpu_i)
	}
	return fmt.bprintf(buf, "%s", mstr)
}

// Quiet runaway cue shown beside the inspector button ONLY when runaway == true.
proc_res_format_runaway_cue :: proc(rss_bytes: u64, cpu_pct: f32, reason: Proc_Runaway_Reason, buf: []u8) -> string {
	switch reason {
	case .Rss, .Both:
		return proc_res_format_bytes(rss_bytes, buf)
	case .Cpu:
		return fmt.bprintf(buf, "%d%% CPU", int(math.round(f64(max(f32(0), cpu_pct)))))
	case .None:
		return ""
	}
	return ""
}

// Plain sentence-case label for the workspace popover row.
proc_res_row_label :: proc(reason: Proc_Runaway_Reason) -> string {
	switch reason {
	case .Rss, .Both: return "High memory"
	case .Cpu:        return "High CPU"
	case .None:       return "Process"
	}
	return "Process"
}

// Hover tooltip breakdown with process count and root PID.
proc_res_format_tooltip :: proc(s: Proc_Res_Sample, buf: []u8) -> string {
	mbuf: [32]u8
	mstr := proc_res_format_bytes(s.rss_bytes, mbuf[:])
	cpu_i := int(math.round(f64(max(f32(0), s.cpu_pct))))
	pc := max(s.proc_count, i32(1))
	psuffix := pc == 1 ? "process" : "processes"
	if s.pid > 0 {
		return fmt.bprintf(buf, "%s memory · %d%% CPU · %d %s · PID %d", mstr, cpu_i, pc, psuffix, s.pid)
	}
	return fmt.bprintf(buf, "%s memory · %d%% CPU · %d %s", mstr, cpu_i, pc, psuffix)
}

// ── Wire serialization & client apply ────────────────────────────────────────

proc_res_event_json :: proc(entries: []Proc_Res_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 256, allocator)
	strings.write_string(&sb, `{"ev":"proc_resources","threads":[`)
	for &e, i in entries {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, e.thread_id)
		fmt.sbprintf(&sb, `,"pid":%d,"rss_bytes":%d,"cpu_pct":%.1f,"proc_count":%d,"runaway":%v,"runaway_kind":%d}`,
			e.pid, e.rss_bytes, e.cpu_pct, e.proc_count, e.runaway, int(e.runaway_kind))
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// Applies `{"ev":"proc_resources","threads":[...]}` to the client's cached Store_State.
// Returns true when any thread's resource state changed meaningfully.
proc_res_client_apply :: proc(c: ^Daemon_Client, obj: json.Object) -> (changed: bool, runaway_changed: bool) {
	arr, is_a := obj["threads"].(json.Array)
	if !is_a do return false, false

	// Track which threads are present in this snapshot so finished ones are zeroed out.
	seen := make([]bool, len(c.state.threads), context.temp_allocator)
	for item in arr {
		to, is_o := item.(json.Object)
		if !is_o do continue
		tid := json_obj_str(to, "id", "")
		if len(tid) == 0 do continue
		ti := store_find_thread(&c.state, tid)
		if ti < 0 do continue
		seen[ti] = true
		th := &c.state.threads[ti]
		rss := u64(max(i64(0), json_obj_i64(to, "rss_bytes", 0)))
		cpu := json_obj_f32(to, "cpu_pct", 0)
		pc := i32(max(i64(0), json_obj_i64(to, "proc_count", 0)))
		rw := json_obj_bool(to, "runaway", false)
		rk := Proc_Runaway_Reason(clamp(json_obj_int(to, "runaway_kind", 0), 0, int(Proc_Runaway_Reason.Both)))
		if th.res_rss_bytes != rss || math.abs(th.res_cpu_pct - cpu) >= 0.5 || th.res_proc_count != pc || th.res_runaway != rw || th.res_runaway_kind != rk {
			if th.res_runaway != rw || th.res_runaway_kind != rk do runaway_changed = true
			th.res_rss_bytes = rss
			th.res_cpu_pct = cpu
			th.res_proc_count = pc
			th.res_runaway = rw
			th.res_runaway_kind = rk
			changed = true
		}
	}

	for &th, i in c.state.threads {
		if seen[i] do continue
		if th.res_rss_bytes != 0 || th.res_cpu_pct != 0 || th.res_proc_count != 0 || th.res_runaway {
			if th.res_runaway do runaway_changed = true
			th.res_rss_bytes = 0
			th.res_cpu_pct = 0
			th.res_proc_count = 0
			th.res_runaway = false
			th.res_runaway_kind = .None
			changed = true
		}
	}
	return
}

// ── Non-blocking daemon background sampler ───────────────────────────────────

@(private = "file")
proc_res_worker_free :: proc(w: ^Proc_Res_Worker) {
	if w == nil do return
	ha := runtime.heap_allocator()
	for &it in w.items do delete(it.thread_id, ha)
	delete(w.items)
	free(w, ha)
}

@(private = "file")
proc_res_worker_run :: proc(w: ^Proc_Res_Worker) {
	defer free_all(context.temp_allocator)
	n := len(w.items)
	if n > 0 {
		pids := make([]i32, n, context.temp_allocator)
		rss := make([]u64, n, context.temp_allocator)
		cpu_ns := make([]u64, n, context.temp_allocator)
		pcount := make([]i32, n, context.temp_allocator)
		for i in 0 ..< n do pids[i] = w.items[i].pid

		_ = diri_proc_tree_sample(raw_data(pids), i32(n), raw_data(rss), raw_data(cpu_ns), raw_data(pcount))

		need_ps := false
		for i in 0 ..< n {
			w.items[i].rss_bytes = rss[i]
			w.items[i].cpu_ns = cpu_ns[i]
			w.items[i].proc_count = pcount[i]
			when ODIN_OS != .Windows {
				if pcount[i] == 0 && pids[i] > 1 && diri_pid_alive(pids[i]) == 1 {
					need_ps = true
				}
			}
		}

		// Fallback to `ps` only if native proc_pidinfo/procfs missed an alive PID.
		when ODIN_OS != .Windows {
			if need_ps {
				if st, out, _, err := proc_exec(os.Process_Desc{command = {"/bin/ps", "-axo", "pid=,ppid=,rss=,%cpu="}}, context.temp_allocator); err == nil && st.exit_code == 0 && len(out) > 0 {
					ps_str := string(out)
					for i in 0 ..< n {
						if w.items[i].proc_count == 0 && w.items[i].pid > 1 {
							prss, pcpu, pcnt := proc_res_parse_ps_tree(ps_str, w.items[i].pid)
							if pcnt > 0 {
								w.items[i].rss_bytes = prss
								w.items[i].cpu_pct = pcpu
								w.items[i].proc_count = pcnt
								w.items[i].from_ps = true
							}
						}
					}
				}
			}
		}
	}
	w.sample_ms = diri_awake_ms()
	sync.atomic_store_explicit(&w.done, true, .Release)
}

@(private = "file")
proc_res_sync_threads :: proc(d: ^Daemon) {
	for &th in d.state.threads {
		if e := proc_res_find(d.proc_res.entries[:], th.id); e != nil && thread_working(&th) {
			th.res_rss_bytes = e.rss_bytes
			th.res_cpu_pct = e.cpu_pct
			th.res_proc_count = e.proc_count
			th.res_runaway = e.runaway
			th.res_runaway_kind = e.runaway_kind
		} else if th.res_rss_bytes != 0 || th.res_proc_count != 0 || th.res_runaway {
			th.res_rss_bytes = 0
			th.res_cpu_pct = 0
			th.res_proc_count = 0
			th.res_runaway = false
			th.res_runaway_kind = .None
		}
	}
}

@(private = "file")
proc_res_broadcast :: proc(d: ^Daemon) {
	has_app := false
	for &c in d.clients {
		if c.is_app && !c.quiet {
			has_app = true
			break
		}
	}
	if !has_app do return
	line := proc_res_event_json(d.proc_res.entries[:], context.temp_allocator)
	for &c in d.clients {
		if c.is_app && !c.quiet && !c.waiting {
			_ = daemon_send_line(c.fd, line)
		}
	}
}

// Called once per daemon loop turn. Zero syscalls when idle or between sample intervals.
proc_res_daemon_tick :: proc(d: ^Daemon) {
	pr := &d.proc_res

	// 1. Harvest completed background sample.
	if w := pr.worker; w != nil {
		if !sync.atomic_load_explicit(&w.done, .Acquire) do return
		proc_res_reconcile(&pr.entries, w.items[:], w.sample_ms)
		pr.last_sample_ms = w.sample_ms
		proc_res_worker_free(w)
		pr.worker = nil
		proc_res_sync_threads(d)
		proc_res_broadcast(d)
	}

	// 2. Collect running local jobs (never sample remote SSH jobs locally).
	active_count := 0
	for &j in d.jobs {
		if !j.exited && j.pid > 1 && len(j.remote_host) == 0 {
			active_count += 1
		}
	}
	if active_count == 0 {
		if pr.had_active || len(pr.entries) > 0 {
			pr.had_active = false
			for &e in pr.entries do delete(e.thread_id)
			clear(&pr.entries)
			proc_res_sync_threads(d)
			proc_res_broadcast(d)
		}
		return
	}
	pr.had_active = true

	// 3. Respect low-frequency sampling interval.
	now_ms := diri_awake_ms()
	if pr.last_sample_ms > 0 && now_ms - pr.last_sample_ms < PROC_RES_SAMPLE_INTERVAL_MS do return

	ha := runtime.heap_allocator()
	w := new(Proc_Res_Worker, ha)
	w.items = make([dynamic]Proc_Res_Raw, 0, min(active_count, PROC_RES_MAX_JOBS), ha)
	for &j in d.jobs {
		if len(w.items) >= PROC_RES_MAX_JOBS do break
		if j.exited || j.pid <= 1 || len(j.remote_host) > 0 do continue
		append(&w.items, Proc_Res_Raw{
			thread_id = strings.clone(j.thread_id, ha),
			pid       = j.pid,
		})
	}
	pr.worker = w
	if thread.create_and_start_with_poly_data(w, proc_res_worker_run, init_context = runtime.default_context(), self_cleanup = true) == nil {
		proc_res_worker_free(w)
		pr.worker = nil
	}
}

proc_res_daemon_shutdown :: proc(d: ^Daemon) {
	pr := &d.proc_res
	if w := pr.worker; w != nil {
		for i := 0; i < 40 && !sync.atomic_load_explicit(&w.done, .Acquire); i += 1 {
			time.sleep(25 * time.Millisecond)
		}
		if sync.atomic_load_explicit(&w.done, .Acquire) {
			proc_res_worker_free(w)
		}
		pr.worker = nil
	}
	for &e in pr.entries do delete(e.thread_id)
	delete(pr.entries)
	pr^ = {}
}

// Helper for UI: returns the active thread's live resource sample if it is running locally and sampled.
app_active_proc_res :: proc(app: ^App_State) -> (s: Proc_Res_Sample, ok: bool) {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return {}, false
	a := &app.agents[app.active_agent]
	if row_kind(a) != .Chat do return {}, false
	if remote_agent_is(a) do return {}, false
	tid := agent_id(a)
	if len(tid) == 0 do return {}, false
	ti := store_find_thread(&app.client.state, tid)
	if ti < 0 do return {}, false
	th := &app.client.state.threads[ti]
	if !thread_working(th) do return {}, false
	if th.res_rss_bytes == 0 && th.res_proc_count == 0 do return {}, false
	return Proc_Res_Sample{
		rss_bytes    = th.res_rss_bytes,
		cpu_pct      = th.res_cpu_pct,
		proc_count   = th.res_proc_count,
		pid          = th.live_pid,
		runaway      = th.res_runaway,
		runaway_kind = th.res_runaway_kind,
	}, true
}

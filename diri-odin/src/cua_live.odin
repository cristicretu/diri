package diri

// Live Computer Review Stream (Daemon relay + Client per-thread 32-frame ring buffer).
//
// `diri-cua` sends fire-and-forget `{"op":"cua_live",...}` notifications to the daemon socket
// after `cua_open`, `cua_act`, `cua_observe`, `cua_skills`, and `cua_close`. The daemon keeps
// an in-memory bounded ring per thread (never written to state.json) and broadcasts
// `{"ev":"cua_live",...}` to connected GUI clients for the side-by-side Computer review pane.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

CUA_LIVE_MAX_FRAMES  :: 32
CUA_LIVE_MAX_THREADS :: 32

Cua_Live_Frame :: struct {
	thread_id:  string,
	surface:    string,
	host:       string,
	url:        string,
	title:      string,
	action:     string,
	image_path: string,
	step:       int,
	ts_ms:      i64,
	closed:     bool,
}

Cua_Live_Thread :: struct {
	thread_id: string,
	frames:    [dynamic]Cua_Live_Frame,
	active:    bool,
}

Cua_Live_Store :: struct {
	mu:      sync.Mutex,
	threads: [dynamic]Cua_Live_Thread,
	version: u64,
}

g_cua_live_daemon: Cua_Live_Store
g_cua_live:        Cua_Live_Store

@(private = "file")
cua_live_frame_destroy :: proc(f: ^Cua_Live_Frame) {
	delete(f.thread_id)
	delete(f.surface)
	delete(f.host)
	delete(f.url)
	delete(f.title)
	delete(f.action)
	delete(f.image_path)
	f^ = {}
}

@(private = "file")
cua_live_thread_destroy :: proc(t: ^Cua_Live_Thread) {
	delete(t.thread_id)
	for &f in t.frames do cua_live_frame_destroy(&f)
	delete(t.frames)
	t^ = {}
}

cua_live_store_clear :: proc(st: ^Cua_Live_Store) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	for &t in st.threads do cua_live_thread_destroy(&t)
	delete(st.threads)
	st.threads = nil
	st.version += 1
}

cua_live_parse_frame :: proc(obj: json.Object) -> (f: Cua_Live_Frame, ok: bool) {
	tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
	if len(tid) == 0 do return {}, false
	f = Cua_Live_Frame{
		thread_id  = strings.clone(tid),
		surface    = strings.clone(strings.trim_space(json_obj_str(obj, "surface", ""))),
		host       = strings.clone(strings.trim_space(json_obj_str(obj, "host", ""))),
		url        = strings.clone(strings.trim_space(json_obj_str(obj, "url", ""))),
		title      = strings.clone(strings.trim_space(json_obj_str(obj, "title", ""))),
		action     = strings.clone(strings.trim_space(json_obj_str(obj, "action", ""))),
		image_path = strings.clone(strings.trim_space(json_obj_str(obj, "image_path", ""))),
		step       = int(json_obj_i64(obj, "step", 0)),
		ts_ms      = json_obj_i64(obj, "ts_ms", 0),
		closed     = json_obj_bool(obj, "closed", false),
	}
	return f, true
}

cua_live_event_json :: proc(f: ^Cua_Live_Frame, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ev":"cua_live","thread_id":`)
	json_write_str(&sb, f.thread_id)
	strings.write_string(&sb, `,"surface":`)
	json_write_str(&sb, f.surface)
	strings.write_string(&sb, `,"host":`)
	json_write_str(&sb, f.host)
	strings.write_string(&sb, `,"url":`)
	json_write_str(&sb, f.url)
	strings.write_string(&sb, `,"title":`)
	json_write_str(&sb, f.title)
	strings.write_string(&sb, `,"action":`)
	json_write_str(&sb, f.action)
	strings.write_string(&sb, `,"image_path":`)
	json_write_str(&sb, f.image_path)
	fmt.sbprintf(&sb, `,"step":%d,"ts_ms":%d,"closed":%s}`, f.step, f.ts_ms, f.closed ? "true" : "false")
	return strings.to_string(sb)
}

cua_live_store_push :: proc(st: ^Cua_Live_Store, frame: Cua_Live_Frame) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	idx := -1
	for &t, i in st.threads {
		if t.thread_id == frame.thread_id {
			idx = i
			break
		}
	}
	if idx < 0 {
		if len(st.threads) >= CUA_LIVE_MAX_THREADS {
			cua_live_thread_destroy(&st.threads[0])
			ordered_remove(&st.threads, 0)
		}
		append(&st.threads, Cua_Live_Thread{thread_id = strings.clone(frame.thread_id)})
		idx = len(st.threads) - 1
	}
	th := &st.threads[idx]
	// Carry forward the last image_path/url/title on a `closed` frame so the user can still review it.
	f := frame
	if len(th.frames) > 0 {
		prev := &th.frames[len(th.frames) - 1]
		if len(f.image_path) == 0 && len(prev.image_path) > 0 do f.image_path = strings.clone(prev.image_path)
		if len(f.url) == 0 && len(prev.url) > 0 do f.url = strings.clone(prev.url)
		if len(f.title) == 0 && len(prev.title) > 0 do f.title = strings.clone(prev.title)
		if len(f.host) == 0 && len(prev.host) > 0 do f.host = strings.clone(prev.host)
	}
	if len(th.frames) >= CUA_LIVE_MAX_FRAMES {
		cua_live_frame_destroy(&th.frames[0])
		ordered_remove(&th.frames, 0)
	}
	append(&th.frames, f)
	th.active = !f.closed
	st.version += 1
}

// ── Daemon Side ──────────────────────────────────────────────────────────────

cua_live_daemon_op :: proc(d: ^Daemon, obj: json.Object) {
	f, ok := cua_live_parse_frame(obj)
	if !ok do return
	ev := cua_live_event_json(&f, context.temp_allocator)
	cua_live_store_push(&g_cua_live_daemon, f)
	daemon_broadcast_line(d, ev)
}

cua_live_replay_to_client :: proc(fd: i32) {
	sync.mutex_lock(&g_cua_live_daemon.mu)
	defer sync.mutex_unlock(&g_cua_live_daemon.mu)
	for &th in g_cua_live_daemon.threads {
		if len(th.frames) == 0 do continue
		// Send the latest frame for each active/recent thread on reconnect.
		latest := &th.frames[len(th.frames) - 1]
		_ = daemon_send_line(fd, cua_live_event_json(latest, context.temp_allocator))
	}
}

// ── Client Side ──────────────────────────────────────────────────────────────

cua_live_ingest_event :: proc(obj: json.Object) -> bool {
	f, ok := cua_live_parse_frame(obj)
	if !ok do return false
	cua_live_store_push(&g_cua_live, f)
	return true
}

cua_live_thread_frame_count :: proc(thread_id: string) -> (count: int, active: bool) {
	if len(thread_id) == 0 do return 0, false
	sync.mutex_lock(&g_cua_live.mu)
	defer sync.mutex_unlock(&g_cua_live.mu)
	for &th in g_cua_live.threads {
		if th.thread_id == thread_id {
			return len(th.frames), th.active
		}
	}
	return 0, false
}

// Copies frame at `index` (or latest when `index < 0`) into temp-allocated strings for UI rendering.
cua_live_get_frame :: proc(thread_id: string, index: int, allocator := context.temp_allocator) -> (frame: Cua_Live_Frame, resolved_idx: int, total: int, ok: bool) {
	if len(thread_id) == 0 do return {}, 0, 0, false
	sync.mutex_lock(&g_cua_live.mu)
	defer sync.mutex_unlock(&g_cua_live.mu)
	for &th in g_cua_live.threads {
		if th.thread_id != thread_id do continue
		total = len(th.frames)
		if total == 0 do return {}, 0, 0, false
		idx := index < 0 ? (total - 1) : clamp(index, 0, total - 1)
		src := &th.frames[idx]
		return Cua_Live_Frame{
			thread_id  = strings.clone(src.thread_id, allocator),
			surface    = strings.clone(src.surface, allocator),
			host       = strings.clone(src.host, allocator),
			url        = strings.clone(src.url, allocator),
			title      = strings.clone(src.title, allocator),
			action     = strings.clone(src.action, allocator),
			image_path = strings.clone(src.image_path, allocator),
			step       = src.step,
			ts_ms      = src.ts_ms,
			closed     = src.closed,
		}, idx, total, true
	}
	return {}, 0, 0, false
}

// Returns the latest CUA live frame matching `surface_id` (e.g. "sim:<udid>" or "mirror:<wid>")
// across all threads so the Phone pane can reuse CUA frames directly without double-capturing.
cua_live_latest_for_surface :: proc(
	surface_id: string,
	allocator := context.temp_allocator,
) -> (frame: Cua_Live_Frame, active: bool, ok: bool) {
	if len(surface_id) == 0 do return {}, false, false
	sync.mutex_lock(&g_cua_live.mu)
	defer sync.mutex_unlock(&g_cua_live.mu)

	best: ^Cua_Live_Frame = nil
	best_active := false
	best_ts: i64 = -1
	for &th in g_cua_live.threads {
		if len(th.frames) == 0 do continue
		last := &th.frames[len(th.frames) - 1]
		if last.surface != surface_id do continue
		if best == nil || (th.active && !best_active) || (th.active == best_active && last.ts_ms >= best_ts) {
			best = last
			best_active = th.active
			best_ts = last.ts_ms
		}
	}
	if best == nil do return {}, false, false
	return Cua_Live_Frame{
		thread_id  = strings.clone(best.thread_id, allocator),
		surface    = strings.clone(best.surface, allocator),
		host       = strings.clone(best.host, allocator),
		url        = strings.clone(best.url, allocator),
		title      = strings.clone(best.title, allocator),
		action     = strings.clone(best.action, allocator),
		image_path = strings.clone(best.image_path, allocator),
		step       = best.step,
		ts_ms      = best.ts_ms,
		closed     = best.closed,
	}, best_active, true
}

// ── Background Click-to-Interact (never blocks the 120 Hz Metal UI thread) ───

@(private = "file")
Cua_Live_Click_Job :: struct {
	cua_bin:   string,
	surface:   string,
	thread_id: string,
	sock_path: string,
	nx, ny:    f32,
}

cua_live_click_surface_async :: proc(surface, thread_id, sock_path: string, nx, ny: f32) -> bool {
	if len(surface) == 0 do return false
	bin, found := computer_use_discover_binary("", context.temp_allocator)
	if !found || len(bin) == 0 do return false

	job := new(Cua_Live_Click_Job)
	job^ = Cua_Live_Click_Job{
		cua_bin   = strings.clone(bin),
		surface   = strings.clone(surface),
		thread_id = strings.clone(thread_id),
		sock_path = strings.clone(sock_path),
		nx        = clamp(nx, 0.01, 0.99),
		ny        = clamp(ny, 0.01, 0.99),
	}
	th := thread.create_and_start_with_poly_data(job, proc(j: ^Cua_Live_Click_Job) {
		context = runtime.default_context()
		defer {
			delete(j.cua_bin)
			delete(j.surface)
			delete(j.thread_id)
			delete(j.sock_path)
			free(j)
		}
		args_json := fmt.tprintf(
			`{{"surface":%q,"actions":[{{"op":"click","x":%.4f,"y":%.4f}}]}}`,
			j.surface, j.nx, j.ny,
		)
		env := [2]string{
			fmt.tprintf("DIRI_SESSION_ID=%s", j.thread_id),
			fmt.tprintf("DIRI_SOCKET=%s", j.sock_path),
		}
		_, _, _, _ = proc_exec(
			os.Process_Desc{
				command = {j.cua_bin, "call", "cua_act", args_json},
				env     = len(j.sock_path) > 0 ? env[:] : nil,
			},
			context.temp_allocator,
		)
		diri_os_request_render()
	})
	if th == nil {
		delete(job.cua_bin); delete(job.surface); delete(job.thread_id); delete(job.sock_path); free(job)
		return false
	}
	return true
}

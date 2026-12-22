package diri

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ── Frame-drop recorder ──────────────────────────────────────────────────────
// Always on. Every frame costs a few clock reads and one fixed-size ring write (no allocation).
// Disk is touched only for a late frame that says something (perf_detail), plus one summary line per
// 10 s of activity. Logs: ~/.diri-odin/perf/frames-YYYY-MM-DD.jsonl, a week of them at most
// (perf_prune.odin). Nothing the person wrote or named is in them: no text, titles, paths or ids.
// Each drop carries enough context to re-run it headlessly: `diri-odin --perf-replay <log> --serial N`.
//
// Env: DIRI_PERF=0 disables; DIRI_PERF_ALL=1 logs every frame (heavy, for short sessions).

Frame_Stats :: struct {
	serial:           u64,
	t_start_ms:       f64,
	interval_ms:      f32,
	budget_ms:        f32,
	cpu_ms:           f32,
	app_ms:           f32,
	drawable_wait_ms: f32,
	encode_ms:        f32,
	gpu_ms:           f32,
	missed:           i32,
	continuous:       i32,
	display_hz:       i32,
	trigger:          i32,
	quads:            u32,
	rss_mb:           f32,
}

Perf_Phase :: enum u8 {
	Poll,     // daemon stream, terminals, notes, voice
	Layout,   // pre-event geometry + hit rects
	Events,   // input handling
	Anim,     // springs, sidebar geometry, hover
	Sidebar,  // sidebar draw
	Sheet,    // chat / note / terminal / browser draw
	Overlays, // peek, tooltips, menus, settings, palette
}

Perf_View :: enum u8 {
	Home,
	Chat,
	Terminal,
	Browser,
	Phone,
	Note,
	Onboarding,
}

PERF_RING :: 128
PERF_CONTEXT_FRAMES :: 24
PERF_SUMMARY_EVERY_MS :: 10_000.0
PERF_MAX_RECORDS_PER_SEC :: 30
PERF_MAX_BYTES_PER_DAY :: 32 * 1024 * 1024
PERF_SNAPSHOT_MIN_GAP_MS :: 5_000.0
PERF_IO_MAX_ITEMS :: 256
PERF_IO_MAX_BYTES :: 4 * 1024 * 1024
PERF_SNAP_SEEN_CAP :: 64

Perf_Frame :: struct {
	native:      Frame_Stats, // filled at the start of the next frame
	has_native:  bool,
	app_ms:      f32,
	phase_ms:    [Perf_Phase]f32,
	view:        Perf_View,
	overlay:     bool,
	sb_drag:     bool,
	ev_mask:     u16,
	ev_count:    u16,
	scroll_dy:   f32,
	scroll_x:    f32,
	scroll_y:    f32,
	chat_scroll: f32,
	sb_scroll:   f32,
	msg_count:   i32,
	quads:       i32,
	w, h:        f32,
	zoom:        f32,
	thread_id:   [48]u8,
	thread_len:  u8,
}

Perf_Snap_Seen :: struct {
	chat:  u64,
	msgs:  int,
	bytes: int,
	name:  u64, // random: a name made from the chat would say which one it was
}

Perf_Recorder :: struct {
	enabled:      bool,
	log_every:    bool,
	replay:       bool, // headless replay: time phases, never write the daily log

	ring:         [PERF_RING]Perf_Frame,
	head:         int, // index of the newest committed frame
	count:        int,
	cur:          Perf_Frame,
	frame_t0:     time.Tick,
	lap_t0:       time.Tick,
	in_frame:     bool,

	log_day:      i32,
	log_path_buf: [512]u8,
	log_path_len: int,

	// Rolling window for the 10 s summary.
	win_start_ms:  f64,
	win_frames:    int,
	win_drops:     int,
	win_missed:    int,
	win_slow:      int,
	win_n:         int,
	win_interval:  [1024]f32,
	win_cpu:       [1024]f32,
	win_app_max:   f32,
	win_wait_max:  f32,
	win_gpu_max:   f32,
	win_phase_max: [Perf_Phase]f32,
	win_light:     int, // late frames that are only counted (perf_detail), by view and by trigger
	win_light_view:    [Perf_View][2]int, // [1]: with something over the page
	win_light_trigger: [4]int,

	rate_sec_ms:   f64,
	rate_count:    int,
	suppressed:    int,

	snap_last_ms:  f64,
	snap_seen:     [PERF_SNAP_SEEN_CAP]Perf_Snap_Seen, // a ring
	snap_seen_n:   int,
	snap_prunes:   u32, // g_perf_io.prunes when they were seen
}

g_perf: Perf_Recorder

@(private = "file")
Perf_Io_Kind :: enum u8 {
	Line,
	Snapshot,
	Prune,
}

@(private = "file")
Perf_Io_Item :: struct {
	kind:     Perf_Io_Kind,
	day:      i32,
	base_dir: string,
	perf_dir: string,
	rel:      string,
	data:     string,
	snap:     ^Perf_Capture, // .Snapshot: written once its text is replaced
}

// Background disk writer so perf logging never blocks the main UI thread on slow/stalled I/O.
// Kept separate from g_perf so perf_init() can zero g_perf without touching a live mutex/thread.
@(private = "file")
Perf_Io_State :: struct {
	mu:           sync.Mutex,
	cv:           sync.Cond,
	idle_cv:      sync.Cond,
	started:      bool,
	busy:         bool,
	queue:        [dynamic]Perf_Io_Item,
	queued_bytes: int,
	// Owned exclusively by the writer thread.
	log_fd:       i32,
	log_day:      i32,
	log_dir:      string,
	log_bytes:    i64,
	pruned_day:   i32,
	snap_bytes:   i64, // in snapshots on disk, once pruned_day is set
	prunes:       u32, // atomic: how often snapshots may have gone
}

@(private = "file")
g_perf_io := Perf_Io_State{log_fd = -1}

@(private = "file")
perf_io_item_free :: proc(it: ^Perf_Io_Item) {
	ha := runtime.heap_allocator()
	delete(it.base_dir, ha)
	delete(it.perf_dir, ha)
	delete(it.rel, ha)
	delete(it.data, ha)
	perf_capture_free(it.snap)
	it^ = {}
}

@(private = "file")
perf_io_write_item :: proc(it: ^Perf_Io_Item) {
	defer free_all(context.temp_allocator)
	if g_perf_io.pruned_day != it.day { // at start, and when the day changes
		g_perf_io.pruned_day = it.day
		g_perf_io.snap_bytes = perf_prune(it.perf_dir, it.day)
		sync.atomic_add(&g_perf_io.prunes, 1)
	}
	if !perf_may_write(it.perf_dir, .Directory) do return
	switch it.kind {
	case .Prune:
	case .Line:
		if g_perf_io.log_fd < 0 || g_perf_io.log_day != it.day || g_perf_io.log_dir != it.perf_dir {
			if g_perf_io.log_fd >= 0 do diri_fd_close(g_perf_io.log_fd)
			g_perf_io.log_fd = -1
			diri_posix_mkdir_0700(strings.clone_to_cstring(it.base_dir, context.temp_allocator))
			diri_posix_mkdir_0700(strings.clone_to_cstring(it.perf_dir, context.temp_allocator))
			y, m, d := it.day / 10000, (it.day / 100) % 100, it.day % 100
			path := fmt.tprintf("%s/frames-%04d-%02d-%02d.jsonl", it.perf_dir, y, m, d)
			if !perf_may_write(path, .Regular) do return
			g_perf_io.log_fd = diri_open_append_0600(strings.clone_to_cstring(path, context.temp_allocator))
			g_perf_io.log_day = it.day
			ha := runtime.heap_allocator()
			delete(g_perf_io.log_dir, ha)
			g_perf_io.log_dir = strings.clone(it.perf_dir, ha)
			g_perf_io.log_bytes = 0
			if st, err := os.stat(path, context.temp_allocator); err == nil do g_perf_io.log_bytes = st.size
		}
		if g_perf_io.log_fd < 0 || g_perf_io.log_bytes + i64(len(it.data)) > PERF_MAX_BYTES_PER_DAY do return
		_ = diri_fd_write_all(g_perf_io.log_fd, raw_data(it.data), i32(len(it.data)))
		g_perf_io.log_bytes += i64(len(it.data))
	case .Snapshot:
		path := fmt.tprintf("%s/%s", it.perf_dir, it.rel)
		if it.snap == nil || os.exists(path) || !perf_may_write(fmt.tprintf("%s/snap", it.perf_dir), .Directory) do return
		json := perf_capture_json(it.snap)
		if i64(len(json)) + g_perf_io.snap_bytes > PERF_MAX_SNAP_BYTES {
			g_perf_io.snap_bytes = perf_prune(it.perf_dir, it.day, PERF_MAX_SNAP_BYTES * 3 / 4)
			sync.atomic_add(&g_perf_io.prunes, 1)
			if i64(len(json)) + g_perf_io.snap_bytes > PERF_MAX_SNAP_BYTES do return
		}
		diri_posix_mkdir_0700(strings.clone_to_cstring(it.base_dir, context.temp_allocator))
		diri_posix_mkdir_0700(strings.clone_to_cstring(it.perf_dir, context.temp_allocator))
		diri_posix_mkdir_0700(strings.clone_to_cstring(fmt.tprintf("%s/snap", it.perf_dir), context.temp_allocator))
		if diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(json), i32(len(json))) == 0 {
			g_perf_io.snap_bytes += i64(len(json))
		}
	}
}

@(private = "file")
perf_io_worker :: proc() {
	context.allocator = runtime.heap_allocator()
	for {
		sync.mutex_lock(&g_perf_io.mu)
		for len(g_perf_io.queue) == 0 {
			g_perf_io.busy = false
			sync.cond_broadcast(&g_perf_io.idle_cv)
			sync.cond_wait(&g_perf_io.cv, &g_perf_io.mu)
		}
		it := g_perf_io.queue[0]
		ordered_remove(&g_perf_io.queue, 0)
		g_perf_io.queued_bytes = max(0, g_perf_io.queued_bytes - perf_io_size(&it))
		g_perf_io.busy = true
		sync.mutex_unlock(&g_perf_io.mu)

		perf_io_write_item(&it)
		perf_io_item_free(&it)
	}
}

@(private = "file")
perf_io_size :: proc(it: ^Perf_Io_Item) -> int {
	return len(it.data) + (it.snap != nil ? it.snap.bytes : 0)
}

// Takes `snap`, also when there is no room for it.
@(private = "file")
perf_io_enqueue :: proc(kind: Perf_Io_Kind, day: i32, base_dir, perf_dir_path, rel, data: string, snap: ^Perf_Capture = nil) -> bool {
	ha := runtime.heap_allocator()
	size := len(data) + (snap != nil ? snap.bytes : 0)
	sync.mutex_lock(&g_perf_io.mu)
	if len(g_perf_io.queue) >= PERF_IO_MAX_ITEMS || g_perf_io.queued_bytes + size > PERF_IO_MAX_BYTES {
		sync.mutex_unlock(&g_perf_io.mu)
		perf_capture_free(snap)
		return false
	}
	if g_perf_io.queue.allocator.procedure == nil {
		g_perf_io.queue = make([dynamic]Perf_Io_Item, 0, 16, ha)
	}
	append(&g_perf_io.queue, Perf_Io_Item{
		kind     = kind,
		day      = day,
		base_dir = strings.clone(base_dir, ha),
		perf_dir = strings.clone(perf_dir_path, ha),
		rel      = len(rel) > 0 ? strings.clone(rel, ha) : "",
		data     = strings.clone(data, ha),
		snap     = snap,
	})
	g_perf_io.queued_bytes += size
	start := !g_perf_io.started
	if start do g_perf_io.started = true
	sync.cond_signal(&g_perf_io.cv)
	sync.mutex_unlock(&g_perf_io.mu)
	if start {
		ctx := runtime.default_context()
		ctx.allocator = runtime.heap_allocator()
		context.allocator = runtime.heap_allocator()
		if thread.create_and_start(perf_io_worker, init_context = ctx, self_cleanup = true) == nil {
			sync.mutex_lock(&g_perf_io.mu)
			g_perf_io.started = false
			for &qit in g_perf_io.queue do perf_io_item_free(&qit)
			clear(&g_perf_io.queue)
			g_perf_io.queued_bytes = 0
			sync.cond_broadcast(&g_perf_io.idle_cv)
			sync.mutex_unlock(&g_perf_io.mu)
			return false
		}
	}
	return true
}

perf_io_flush :: proc(close_fd := false) {
	sync.mutex_lock(&g_perf_io.mu)
	for g_perf_io.started && (len(g_perf_io.queue) > 0 || g_perf_io.busy) {
		sync.cond_wait(&g_perf_io.idle_cv, &g_perf_io.mu)
	}
	if close_fd do g_perf_io.pruned_day = 0
	if close_fd && g_perf_io.log_fd >= 0 {
		diri_fd_close(g_perf_io.log_fd)
		g_perf_io.log_fd = -1
		g_perf_io.log_day = 0
		delete(g_perf_io.log_dir, runtime.heap_allocator())
		g_perf_io.log_dir = ""
		g_perf_io.log_bytes = 0
	}
	sync.mutex_unlock(&g_perf_io.mu)
}

// Old logs and snapshots go, away from the main thread. Also with DIRI_PERF=0: what is there stays private.
perf_prune_start :: proc() {
	base := diri_data_dir(context.temp_allocator)
	lt: [7]i32
	diri_local_time(raw_data(lt[:]))
	_ = perf_io_enqueue(.Prune, lt[0] * 10000 + lt[1] * 100 + lt[2], base, fmt.tprintf("%s/perf", base), "", "")
}

perf_init :: proc(replay := false) {
	g_perf = Perf_Recorder{}
	g_perf.replay = replay
	g_perf.enabled = true
	if v, ok := os.lookup_env("DIRI_PERF", context.temp_allocator); ok && v == "0" do g_perf.enabled = false
	if v, ok := os.lookup_env("DIRI_PERF_ALL", context.temp_allocator); ok && v == "1" do g_perf.log_every = true
}

// Start of app_frame: settle the previous frame with the native pacing facts, then start timing.
perf_frame_begin :: proc(events: [^]Event, event_count: i32) {
	if !g_perf.enabled do return
	if !g_perf.replay && g_perf.count > 0 {
		prev := &g_perf.ring[g_perf.head]
		if !prev.has_native {
			ns: Frame_Stats
			diri_os_last_frame_stats(&ns)
			if ns.serial != 0 {
				prev.native = ns
				prev.has_native = true
				perf_evaluate(prev)
			}
		}
	}
	g_perf.cur = Perf_Frame{}
	for ei in 0 ..< event_count {
		ev := events[ei]
		k := int(ev.kind)
		if k >= 0 && k < 16 do g_perf.cur.ev_mask |= u16(1) << u16(k)
		if ev.kind == .Scroll {
			g_perf.cur.scroll_dy += ev.dy
			g_perf.cur.scroll_x = ev.x
			g_perf.cur.scroll_y = ev.y
		}
	}
	g_perf.cur.ev_count = u16(min(int(event_count), 65535))
	g_perf.frame_t0 = time.tick_now()
	g_perf.lap_t0 = g_perf.frame_t0
	g_perf.in_frame = true
}

// Time since the previous lap is charged to `phase`.
perf_lap :: #force_inline proc(phase: Perf_Phase) {
	if !g_perf.in_frame do return
	now := time.tick_now()
	g_perf.cur.phase_ms[phase] += f32(time.duration_milliseconds(time.tick_diff(g_perf.lap_t0, now)))
	g_perf.lap_t0 = now
}

perf_frame_end :: proc(app: ^App_State, width, height: f32, quads: i32) {
	if !g_perf.in_frame do return
	g_perf.in_frame = false
	f := &g_perf.cur
	f.app_ms = f32(time.duration_milliseconds(time.tick_since(g_perf.frame_t0)))
	f.quads = quads
	f.w = width
	f.h = height
	f.zoom = app.ui_zoom
	f.chat_scroll = app.chat_scroll.offset
	f.sb_scroll = app.sidebar_scroll.offset
	f.overlay = app.beh.overlay_count > 0
	f.sb_drag = sb_drag_active(&app.sb_drag)
	f.view = .Home
	if app.onboarding.active {
		f.view = .Onboarding
	} else if app.active_agent >= 0 && app.active_agent < app.agent_count {
		#partial switch row_kind(&app.agents[app.active_agent]) {
		case .Terminal: f.view = .Terminal
		case .Browser:  f.view = .Browser
		case .Phone:    f.view = .Phone
		case .Note:     f.view = .Note
		case:           f.view = .Chat
		}
	}
	if f.view == .Chat {
		tid := app_active_thread_id(app)
		n := min(len(tid), len(f.thread_id))
		copy(f.thread_id[:n], tid[:n])
		f.thread_len = u8(n)
		if st := app_active_store_thread(app); st != nil do f.msg_count = i32(len(st.messages))
	}
	g_perf.head = (g_perf.head + 1) % PERF_RING
	g_perf.ring[g_perf.head] = f^
	g_perf.count = min(g_perf.count + 1, PERF_RING)
}

perf_view_name :: proc(v: Perf_View) -> string {
	switch v {
	case .Home:       return "home"
	case .Chat:       return "chat"
	case .Terminal:   return "terminal"
	case .Browser:    return "browser"
	case .Phone:      return "phone"
	case .Note:       return "note"
	case .Onboarding: return "onboarding"
	}
	return "?"
}

perf_trigger_name :: proc(t: i32) -> string {
	switch t {
	case 1: return "anim"
	case 2: return "input"
	case 3: return "data"
	}
	return "direct"
}

perf_phase_name :: proc(p: Perf_Phase) -> string {
	switch p {
	case .Poll:     return "poll"
	case .Layout:   return "layout"
	case .Events:   return "events"
	case .Anim:     return "anim"
	case .Sidebar:  return "sidebar"
	case .Sheet:    return "sheet"
	case .Overlays: return "overlays"
	}
	return "?"
}

// A frame "drops" when it missed a vsync inside a continuous stream; it is "slow" when its own
// work (app + encode) exceeded the refresh budget, a stutter waiting to happen even after idle.
// Time blocked in nextDrawable is back-pressure from running ahead of the display, not work.
perf_classify :: proc(ns: Frame_Stats) -> (drop: bool, slow: bool) {
	drop = ns.missed > 0
	slow = ns.budget_ms > 0 && (ns.cpu_ms - ns.drawable_wait_ms) > ns.budget_ms
	return
}

Perf_Detail :: enum u8 {
	Count, // a number in the 10 s summary
	Brief, // what the frame cost, without what led up to it
	Full,  // all of it, and in a chat a snapshot to replay
}

// How much of a late frame is worth writing. Most are one skipped refresh around a frame that did
// little: Diri was not what made it late, and replaying it shows nothing. More refreshes skipped is
// a hitch the person can see, so when and where it was is kept.
perf_detail :: proc(ns: Frame_Stats) -> Perf_Detail {
	work := ns.cpu_ms - ns.drawable_wait_ms
	if ns.budget_ms <= 0 || work * 2 > ns.budget_ms || ns.gpu_ms > ns.budget_ms do return .Full
	return ns.missed > 1 ? .Brief : .Count
}

perf_evaluate :: proc(f: ^Perf_Frame) {
	ns := f.native
	now_ms := ns.t_start_ms
	if g_perf.win_frames == 0 do g_perf.win_start_ms = now_ms

	g_perf.win_frames += 1
	if ns.continuous != 0 && g_perf.win_n < len(g_perf.win_interval) {
		g_perf.win_interval[g_perf.win_n] = ns.interval_ms
		g_perf.win_cpu[g_perf.win_n] = ns.cpu_ms - ns.drawable_wait_ms // work only
		g_perf.win_n += 1
	}
	g_perf.win_app_max = max(g_perf.win_app_max, ns.app_ms)
	g_perf.win_wait_max = max(g_perf.win_wait_max, ns.drawable_wait_ms)
	g_perf.win_gpu_max = max(g_perf.win_gpu_max, ns.gpu_ms)
	for p in Perf_Phase do g_perf.win_phase_max[p] = max(g_perf.win_phase_max[p], f.phase_ms[p])

	drop, slow := perf_classify(ns)
	if drop {
		g_perf.win_drops += 1
		g_perf.win_missed += int(ns.missed)
	}
	if slow do g_perf.win_slow += 1

	if drop || slow || g_perf.log_every {
		kind := drop ? "drop" : (slow ? "slow" : "frame")
		detail := g_perf.log_every ? .Full : perf_detail(ns)
		if detail == .Count {
			g_perf.win_light += 1
			g_perf.win_light_view[f.view][int(f.overlay)] += 1
			g_perf.win_light_trigger[ns.trigger >= 1 && ns.trigger <= 3 ? ns.trigger : 0] += 1
		} else {
			perf_write_frame_record(f, kind, now_ms, detail)
		}
	}
	if now_ms - g_perf.win_start_ms >= PERF_SUMMARY_EVERY_MS {
		perf_write_summary(now_ms)
	}
}

perf_rate_ok :: proc(now_ms: f64) -> bool {
	if now_ms - g_perf.rate_sec_ms >= 1000.0 {
		g_perf.rate_sec_ms = now_ms
		g_perf.rate_count = 0
	}
	if g_perf.rate_count >= PERF_MAX_RECORDS_PER_SEC {
		g_perf.suppressed += 1
		return false
	}
	g_perf.rate_count += 1
	return true
}

perf_local_stamp :: proc(sb: ^strings.Builder) -> (day: i32) {
	lt: [7]i32
	diri_local_time(raw_data(lt[:]))
	fmt.sbprintf(sb, "%04d-%02d-%02dT%02d:%02d:%02d.%03d", lt[0], lt[1], lt[2], lt[3], lt[4], lt[5], lt[6])
	return lt[0] * 10000 + lt[1] * 100 + lt[2]
}

perf_dir :: proc() -> string {
	return fmt.tprintf("%s/perf", diri_data_dir(context.temp_allocator))
}

perf_log_path :: proc() -> string {
	return string(g_perf.log_path_buf[:g_perf.log_path_len])
}

perf_write_line :: proc(line: string, day: i32) {
	if g_perf.replay do return
	base := diri_data_dir(context.temp_allocator)
	pdir := fmt.tprintf("%s/perf", base)
	if g_perf.log_day != day || g_perf.log_path_len == 0 {
		y, m, d := day / 10000, (day / 100) % 100, day % 100
		path := fmt.tprintf("%s/frames-%04d-%02d-%02d.jsonl", pdir, y, m, d)
		g_perf.log_day = day
		n := min(len(path), len(g_perf.log_path_buf))
		copy(g_perf.log_path_buf[:n], path[:n])
		g_perf.log_path_len = n
	}
	_ = perf_io_enqueue(.Line, day, base, pdir, "", line)
}

perf_write_frame_record :: proc(f: ^Perf_Frame, kind: string, now_ms: f64, detail: Perf_Detail = .Full) {
	if g_perf.replay || !perf_rate_ok(now_ms) do return
	ns := f.native
	sb := strings.builder_make(0, 4096, context.temp_allocator)
	strings.write_string(&sb, `{"t":"`)
	day := perf_local_stamp(&sb)
	fmt.sbprintf(&sb, `","kind":"%s","serial":%d,"hz":%d,"budget_ms":%.2f,"interval_ms":%.2f,"missed":%d,"continuous":%v,`,
		kind, ns.serial, ns.display_hz, ns.budget_ms, ns.interval_ms, ns.missed, ns.continuous != 0)
	fmt.sbprintf(&sb, `"cpu_ms":%.3f,"app_ms":%.3f,"wait_ms":%.3f,"encode_ms":%.3f,"gpu_ms":%.3f,"trigger":"%s","quads":%d,"rss_mb":%.1f,`,
		ns.cpu_ms, ns.app_ms, ns.drawable_wait_ms, ns.encode_ms, ns.gpu_ms, perf_trigger_name(ns.trigger), ns.quads, ns.rss_mb)
	strings.write_string(&sb, `"phases":{`)
	for p, i in Perf_Phase {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"%s":%.3f`, perf_phase_name(p), f.phase_ms[p])
	}
	tid := f.thread_len > 0 ? PERF_SNAP_CHAT_ID : ""
	fmt.sbprintf(&sb, `},"view":"%s","overlay":%v,"sb_drag":%v,"thread":"%s","msgs":%d,"chat_scroll":%.1f,"sidebar_scroll":%.1f,"w":%.0f,"h":%.0f,"zoom":%.2f,`,
		perf_view_name(f.view), f.overlay, f.sb_drag, tid, f.msg_count, f.chat_scroll, f.sb_scroll, f.w, f.h, f.zoom)
	fmt.sbprintf(&sb, `"ev_count":%d,"ev_mask":%d,"scroll_dy":%.2f,"scroll_x":%.1f,"scroll_y":%.1f`, f.ev_count, f.ev_mask, f.scroll_dy, f.scroll_x, f.scroll_y)

	if detail == .Full {
		// The frames leading up to this one, oldest first:
		// [interval, cpu, app, missed, scroll_dy, chat_scroll, scroll_x, scroll_y].
		strings.write_string(&sb, `,"prev":[`)
		n := min(PERF_CONTEXT_FRAMES, g_perf.count - 1)
		for k := n; k >= 1; k -= 1 {
			pf := &g_perf.ring[(g_perf.head - k + PERF_RING) % PERF_RING]
			if k != n do strings.write_byte(&sb, ',')
			fmt.sbprintf(&sb, "[%.2f,%.2f,%.2f,%d,%.2f,%.1f,%.1f,%.1f]", pf.native.interval_ms, pf.native.cpu_ms, pf.app_ms, pf.native.missed, pf.scroll_dy, pf.chat_scroll, pf.scroll_x, pf.scroll_y)
		}
		strings.write_string(&sb, "]")
		if snap := perf_snapshot_for_drop(f, now_ms); len(snap) > 0 {
			fmt.sbprintf(&sb, `,"snapshot":"%s"`, snap)
		}
	}
	if g_perf.suppressed > 0 {
		fmt.sbprintf(&sb, `,"suppressed_before":%d`, g_perf.suppressed)
		g_perf.suppressed = 0
	}
	strings.write_string(&sb, "}\n")
	perf_write_line(strings.to_string(sb), day)
}

perf_percentile :: proc(vals: []f32, q: f32) -> f32 {
	if len(vals) == 0 do return 0
	tmp := make([]f32, len(vals), context.temp_allocator)
	copy(tmp, vals)
	// insertion sort: <= 1024 values once per 10 s
	for i in 1 ..< len(tmp) {
		v := tmp[i]
		j := i - 1
		for j >= 0 && tmp[j] > v {
			tmp[j + 1] = tmp[j]
			j -= 1
		}
		tmp[j + 1] = v
	}
	idx := clamp(int(q * f32(len(tmp) - 1) + 0.5), 0, len(tmp) - 1)
	return tmp[idx]
}

perf_write_summary :: proc(now_ms: f64) {
	defer {
		g_perf.win_frames = 0
		g_perf.win_drops = 0
		g_perf.win_missed = 0
		g_perf.win_slow = 0
		g_perf.win_n = 0
		g_perf.win_app_max = 0
		g_perf.win_wait_max = 0
		g_perf.win_gpu_max = 0
		g_perf.win_phase_max = {}
		g_perf.win_light = 0
		g_perf.win_light_view = {}
		g_perf.win_light_trigger = {}
	}
	if g_perf.replay || g_perf.win_frames < 2 do return
	iv := g_perf.win_interval[:g_perf.win_n]
	cpu := g_perf.win_cpu[:g_perf.win_n]
	cpu_p95 := perf_percentile(cpu, 0.95)
	sb := strings.builder_make(0, 1024, context.temp_allocator)
	strings.write_string(&sb, `{"t":"`)
	day := perf_local_stamp(&sb)
	fmt.sbprintf(&sb, `","kind":"summary","window_s":%.1f,"frames":%d,"continuous":%d,"drops":%d,"missed_vsyncs":%d,"slow":%d,`,
		(now_ms - g_perf.win_start_ms) / 1000.0, g_perf.win_frames, g_perf.win_n, g_perf.win_drops, g_perf.win_missed, g_perf.win_slow)
	fmt.sbprintf(&sb, `"interval_p50":%.2f,"interval_p95":%.2f,"interval_p99":%.2f,"work_p50":%.3f,"work_p95":%.3f,"work_p99":%.3f,`,
		perf_percentile(iv, 0.5), perf_percentile(iv, 0.95), perf_percentile(iv, 0.99),
		perf_percentile(cpu, 0.5), cpu_p95, perf_percentile(cpu, 0.99))
	// Uncapped throughput this window: frames/s the CPU side could sustain at its p95 cost.
	fmt.sbprintf(&sb, `"headroom_fps_p95":%.0f,"app_max":%.3f,"wait_max":%.3f,"gpu_max":%.3f,`,
		cpu_p95 > 0 ? 1000.0 / cpu_p95 : 0, g_perf.win_app_max, g_perf.win_wait_max, g_perf.win_gpu_max)
	// Literal brace written apart: fmt reads `{` as an argument index and corrupted the JSON.
	strings.write_string(&sb, `"phase_max":{`)
	for p, i in Perf_Phase {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"%s":%.3f`, perf_phase_name(p), g_perf.win_phase_max[p])
	}
	strings.write_byte(&sb, '}')
	if g_perf.win_light > 0 { // late frames with no record of their own
		fmt.sbprintf(&sb, `,"light":%d`, g_perf.win_light)
		strings.write_string(&sb, `,"light_views":{`)
		sep := ""
		for v in Perf_View do for n, over in g_perf.win_light_view[v] {
			if n == 0 do continue
			fmt.sbprintf(&sb, `%s"%s%s":%d`, sep, perf_view_name(v), over == 1 ? " +overlay" : "", n)
			sep = ","
		}
		strings.write_string(&sb, `},"light_triggers":{`)
		sep = ""
		for n, tr in g_perf.win_light_trigger {
			if n == 0 do continue
			fmt.sbprintf(&sb, `%s"%s":%d`, sep, perf_trigger_name(i32(tr)), n)
			sep = ","
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "}\n")
	perf_write_line(strings.to_string(sb), day)
}

// Saves what replaying a late frame in a chat needs (perf_capture). A chat that barely changed since
// its last snapshot uses that one again.
perf_snapshot_for_drop :: proc(f: ^Perf_Frame, now_ms: f64) -> string {
	if f.view != .Chat || f.thread_len == 0 || !g_app.client.has_state do return ""
	st := &g_app.client.state
	ti := store_find_thread(st, string(f.thread_id[:f.thread_len]))
	if ti < 0 do return ""
	th := &st.threads[ti]
	now := Perf_Snap_Seen{chat = text_hash(th.id), msgs = len(th.messages)}
	for &m in th.messages do now.bytes += len(m.text)
	if n := sync.atomic_load(&g_perf_io.prunes); n != g_perf.snap_prunes { // the ones seen may be gone
		g_perf.snap_prunes = n
		g_perf.snap_seen_n = 0
	}
	for s in g_perf.snap_seen[:min(g_perf.snap_seen_n, PERF_SNAP_SEEN_CAP)] {
		if s.chat == now.chat && s.msgs == now.msgs && abs(s.bytes - now.bytes) <= s.bytes / 16 do return fmt.tprintf(PERF_SNAP_REL, s.name)
	}
	if now.bytes > PERF_IO_MAX_BYTES / 2 do return "" // the copy alone would make another frame late
	if g_perf.snap_last_ms > 0 && now_ms - g_perf.snap_last_ms < PERF_SNAPSHOT_MIN_GAP_MS do return ""
	g_perf.snap_last_ms = now_ms
	snap := perf_capture(st, ti)
	if snap == nil do return ""
	now.name = rand.uint64()
	rel := fmt.tprintf(PERF_SNAP_REL, now.name)
	base := diri_data_dir(context.temp_allocator)
	lt: [7]i32
	diri_local_time(raw_data(lt[:]))
	day := lt[0] * 10000 + lt[1] * 100 + lt[2]
	if !perf_io_enqueue(.Snapshot, day, base, fmt.tprintf("%s/perf", base), rel, "", snap) do return ""
	g_perf.snap_seen[g_perf.snap_seen_n % PERF_SNAP_SEEN_CAP] = now
	g_perf.snap_seen_n += 1
	return rel
}

@(test)
test_perf_classify_and_percentiles :: proc(t: ^testing.T) {
	// 120 Hz: a 25 ms gap inside a scroll stream missed two vsyncs.
	d, s := perf_classify(Frame_Stats{budget_ms = 8.33, interval_ms = 25, missed = 2, cpu_ms = 3, continuous = 1})
	testing.expect(t, d && !s, "missed vsync is a drop, cheap frame is not slow")
	d2, s2 := perf_classify(Frame_Stats{budget_ms = 8.33, interval_ms = 400, missed = 0, cpu_ms = 12})
	testing.expect(t, !d2 && s2, "first frame after idle is not a drop, but 12 ms CPU is slow")
	vals := [5]f32{5, 1, 4, 2, 3}
	d3, s3 := perf_classify(Frame_Stats{budget_ms = 8.33, interval_ms = 8.0, cpu_ms = 8.4, drawable_wait_ms = 7.9, continuous = 1})
	testing.expect(t, !d3 && !s3, "waiting on a drawable while on pace is neither drop nor slow")
	testing.expect_value(t, perf_percentile(vals[:], 0.5), f32(3))
	testing.expect_value(t, perf_percentile(vals[:], 1.0), f32(5))
}

@(test)
test_perf_async_writer_writes_jsonl_off_main_thread :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	tmp, mk_err := os.make_directory_temp("", "diri-perf-test-*", context.temp_allocator)
	testing.expect(t, mk_err == nil, "temp dir created")
	if mk_err != nil do return
	prev_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp)
	defer {
		perf_io_flush(close_fd = true)
		g_test_data_dir = prev_dir
		_ = os.remove_all(tmp)
	}

	perf_init(false)
	day: i32 = 20261216
	perf_write_line("{\"kind\":\"drop\",\"serial\":1}\n", day)
	perf_write_line("{\"kind\":\"summary\",\"frames\":10}\n", day)
	perf_io_flush(close_fd = true)

	path := perf_log_path()
	testing.expect(t, strings.has_suffix(path, "/perf/frames-2026-12-16.jsonl"), "log path recorded")
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil, "perf jsonl written by background worker")
	if err == nil {
		got := string(data)
		testing.expect(t, strings.contains(got, "\"serial\":1"), "first record written")
		testing.expect(t, strings.contains(got, "\"frames\":10"), "second record written")
	}
}

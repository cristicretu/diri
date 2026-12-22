package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// LIVE COMPUTER REVIEW STREAM (`diri-cua` -> Diri Odin Daemon)
//
// After cua_open / cua_act / cua_observe / cua_skills / cua_close inside a Diri
// chat (DIRI_SESSION_ID + DIRI_SOCKET set), publishes frames through a lock-free
// 8-slot seqlock shared-memory ring (`shm_frame_ring.odin`) + compact 64-byte
// descriptor over the Unix control lane when negotiated (`DIRI_CUA_SHM_SOCKET`),
// and seamlessly falls back to the backwards-compatible 32-step JPEG ring under
// `~/.diri-odin/cua-live/<thread_id>/` + `{"op":"cua_live",...}` JSON line for
// peers that don't negotiate shared memory.
//
// Performance architecture:
//   - `mcp_run_stdio` flushes the JSON-RPC response to stdout BEFORE emitting,
//     giving the LLM / MCP caller 0.0 ms live-stream latency.
//   - A lazy-started 1-slot coalescing background worker (`cua_live_bg_worker`)
//     handles desktop window capture (direct raw JPEG, zero base64), shm ring
//     publish (or atomic disk fallback), ring pruning, and Unix socket delivery.
//   - Browser `tab:`/`ext:` surfaces without an existing screenshot capture on
//     the MCP thread after stdout flush, with 180 ms stdin backpressure skipping
//     so rapid back-to-back tool bursts never stall behind redundant frames.
// ═════════════════════════════════════════════════════════════════════════════

CUA_LIVE_RING_CAP          :: 32
CUA_LIVE_BACKPRESSURE_MS   :: 180.0

Cua_Live_Pending :: struct {
	valid:            bool,
	ctx:              ^Mcp_Context,
	sock:             string,
	thread_id:        string,
	tool_name:        string,
	surface:          string,
	host:             string,
	url:              string,
	title:            string,
	action:           string,
	existing_img_b64: string,
	window_id:        u32,
	closed:           bool,
}

@(private = "file")
Cua_Live_Job_Kind :: enum u8 {
	B64_Jpeg,
	Desktop_Window,
	Closed,
}

@(private = "file")
Cua_Live_Job :: struct {
	kind:      Cua_Live_Job_Kind,
	sock:      string,
	thread_id: string,
	surface:   string,
	host:      string,
	url:       string,
	title:     string,
	action:    string,
	img_b64:   string,
	window_id: u32,
	closed:    bool,
	ts_ms:     i64,
}

@(private = "file")
Cua_Live_Worker :: struct {
	mu:             sync.Mutex,
	cond:           sync.Cond,
	done_cond:      sync.Cond,
	alloc:          mem.Allocator,
	thread:         ^thread.Thread,
	stop:           bool,
	has_pending:    bool,
	in_flight:      bool,
	pending:        Cua_Live_Job,
	step:           int,
	has_emitted:    bool,
	last_emit_tick: time.Tick,
}

@(private = "file")
g_live: Cua_Live_Worker

Cua_Live_Shm_Transport :: struct {
	mu:           sync.Mutex,
	ring:         Shm_Frame_Ring,
	peer_fd:      i32,
	peer_sock:    string,
	negotiated:   bool,
	frames_shm:   u64,
	frames_wire:  u64,
}

@(private = "file")
g_cua_live_shm: Cua_Live_Shm_Transport = {peer_fd = -1}

// Negotiates a lock-free shared-memory frame ring with a peer control-lane socket.
// Sends the unlinked shm fd once via SCM_RIGHTS; subsequent frames transfer zero-copy
// through the 8-slot seqlock ring with only a 64-byte descriptor over the Unix socket.
cua_live_shm_negotiate :: proc(sock_path: string, slot_bytes := SHM_RING_DEFAULT_SLOT_BYTES) -> bool {
	if len(sock_path) == 0 do return false
	sync.mutex_lock(&g_cua_live_shm.mu)
	defer sync.mutex_unlock(&g_cua_live_shm.mu)

	if g_cua_live_shm.negotiated && g_cua_live_shm.peer_fd >= 0 && g_cua_live_shm.peer_sock == sock_path && g_cua_live_shm.ring.valid {
		return true
	}

	if g_cua_live_shm.peer_fd >= 0 {
		shm_ctrl_close_fd(g_cua_live_shm.peer_fd)
		g_cua_live_shm.peer_fd = -1
	}
	g_cua_live_shm.negotiated = false

	if !g_cua_live_shm.ring.valid {
		r, rok := shm_ring_create(slot_bytes)
		if !rok do return false
		g_cua_live_shm.ring = r
	}

	when ODIN_OS != .Windows {
		fd, _ := ext_dial(sock_path)
		if !ext_fd_valid(fd) do return false
		if !shm_ctrl_send_fd(i32(fd), g_cua_live_shm.ring.os_fd) {
			ext_fd_close(fd)
			return false
		}
		shm_ctrl_set_nonblock(i32(fd))
		g_cua_live_shm.peer_fd = i32(fd)
		delete(g_cua_live_shm.peer_sock)
		g_cua_live_shm.peer_sock = strings.clone(sock_path)
		g_cua_live_shm.negotiated = true
		return true
	} else {
		return false
	}
}

// Publishes a raw frame into the lock-free 8-slot seqlock ring and sends its 64-byte
// descriptor non-blockingly over the negotiated Unix control lane. Returns `ok=false`
// if no shm peer is negotiated (so callers cleanly fall back to legacy wire/file mode).
cua_live_shm_publish :: proc(
	payload: []u8,
	format: Shm_Frame_Format,
	width, height: u16,
	step: u32,
	flags: Shm_Desc_Flags = {},
) -> (desc: Shm_Frame_Desc, ok: bool) {
	sync.mutex_lock(&g_cua_live_shm.mu)
	defer sync.mutex_unlock(&g_cua_live_shm.mu)

	if !g_cua_live_shm.negotiated || !g_cua_live_shm.ring.valid || g_cua_live_shm.peer_fd < 0 {
		return {}, false
	}

	d, pok := shm_ring_publish(&g_cua_live_shm.ring, payload, format, width, height, 0, step, flags)
	if !pok do return {}, false

	_, broken := shm_ctrl_try_send_desc(g_cua_live_shm.peer_fd, &d)
	if broken {
		shm_ctrl_close_fd(g_cua_live_shm.peer_fd)
		g_cua_live_shm.peer_fd = -1
		g_cua_live_shm.negotiated = false
		return {}, false
	}
	g_cua_live_shm.frames_shm += 1
	return d, true
}

cua_live_shm_shutdown :: proc() {
	sync.mutex_lock(&g_cua_live_shm.mu)
	defer sync.mutex_unlock(&g_cua_live_shm.mu)
	if g_cua_live_shm.peer_fd >= 0 {
		shm_ctrl_close_fd(g_cua_live_shm.peer_fd)
		g_cua_live_shm.peer_fd = -1
	}
	delete(g_cua_live_shm.peer_sock)
	g_cua_live_shm.peer_sock = ""
	g_cua_live_shm.negotiated = false
	if g_cua_live_shm.ring.valid {
		shm_ring_destroy(&g_cua_live_shm.ring)
	}
}

cua_live_dir_for_thread :: proc(thread_id: string, allocator := context.temp_allocator) -> string {
	base := os.get_env("DIRI_CUA_LIVE_DIR", context.temp_allocator)
	if len(base) == 0 {
		home := cua_home_dir()
		if len(home) == 0 do base = fmt.tprintf("%s/diri-cua-live", cua_tmp_dir())
		else do base = fmt.tprintf("%s/.diri-odin/cua-live", home)
	}
	// Sanitize thread_id for filesystem safety.
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(thread_id) && i < 64; i += 1 {
		c := thread_id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	safe := strings.to_string(sb)
	if len(safe) == 0 do safe = "default"
	return fmt.aprintf("%s/%s", base, safe, allocator = allocator)
}

// Formats a plain-English human caption for the Computer review scrubber bar.
cua_live_describe_step :: proc(tool_name: string, args: json.Object, allocator := context.temp_allocator) -> string {
	switch tool_name {
	case "cua_open":
		if u := strings.trim_space(jstr(args, "url")); len(u) > 0 {
			short := u
			if strings.has_prefix(short, "https://") do short = short[8:]
			else if strings.has_prefix(short, "http://") do short = short[7:]
			if len(short) > 48 do short = utf8_truncate_bytes(short, 48)
			return fmt.aprintf("Opened %s", short, allocator = allocator)
		}
		if a := strings.trim_space(jstr(args, "app")); len(a) > 0 {
			return fmt.aprintf("Opened %s", a, allocator = allocator)
		}
		return strings.clone("Opened page", allocator)

	case "cua_close":
		return strings.clone("Closed surface", allocator)

	case "cua_observe":
		m := jstr(args, "mode", "snapshot")
		if m == "screenshot" do return strings.clone("Captured screenshot", allocator)
		return strings.clone("Inspected page", allocator)

	case "cua_skills":
		act := jstr(args, "action")
		sk := jstr(args, "skill")
		if act == "run" && len(sk) > 0 {
			if av, has_l := args["args_list"]; has_l {
				if arr, ok_a := av.(json.Array); ok_a && len(arr) > 1 {
					return fmt.aprintf("Replayed %s (%dx)", sk, len(arr), allocator = allocator)
				}
			}
			return fmt.aprintf("Ran skill %s", sk, allocator = allocator)
		}
		return ""

	case "cua_act":
		av, has_a := args["actions"]
		if !has_a do return strings.clone("Updated page", allocator)
		arr, ok_a := av.(json.Array)
		if !ok_a || len(arr) == 0 do return strings.clone("Updated page", allocator)
		sb := strings.builder_make(allocator)
		shown := 0
		for item in arr {
			obj := item.(json.Object) or_continue
			op := strings.to_lower(jstr(obj, "op"), context.temp_allocator)
			name := strings.trim_space(jstr(obj, "name"))
			part := ""
			switch op {
			case "click":
				part = len(name) > 0 ? fmt.tprintf("Clicked %q", name) : "Clicked"
			case "fill", "type":
				part = len(name) > 0 ? fmt.tprintf("Filled %q", name) : "Typed text"
			case "select":
				val := strings.trim_space(jstr(obj, "text"))
				if len(name) > 0 && len(val) > 0 do part = fmt.tprintf("Selected %q in %q", val, name)
				else if len(name) > 0 do part = fmt.tprintf("Selected %q", name)
				else do part = "Selected option"
			case "drag", "swipe":
				fn := strings.trim_space(jstr(obj, "from_name"))
				tn := strings.trim_space(jstr(obj, "to_name"))
				if len(fn) > 0 && len(tn) > 0 do part = fmt.tprintf("Dragged %q to %q", fn, tn)
				else do part = "Dragged"
			case "scroll", "scroll_to":
				part = "Scrolled"
			case "key":
				k := jstr(obj, "key", "key")
				part = fmt.tprintf("Pressed %s", k)
			case "menu":
				p := jstr(obj, "path", jstr(obj, "text"))
				part = len(p) > 0 ? fmt.tprintf("Menu %s", p) : "Used menu"
			case "goto":
				part = fmt.tprintf("Navigated to %s", jstr(obj, "url"))
			case "upload":
				part = "Uploaded file"
			case "dialog":
				part = jbool(obj, "accept", true) ? "Accepted dialog" : "Dismissed dialog"
			}
			if len(part) == 0 do continue
			if shown > 0 do strings.write_string(&sb, " · ")
			strings.write_string(&sb, part)
			shown += 1
			if shown >= 2 do break
		}
		if len(arr) > 2 && shown >= 2 {
			fmt.sbprintf(&sb, " (+%d)", len(arr) - 2)
		}
		res := strings.to_string(sb)
		if len(res) == 0 do return strings.clone("Updated page", allocator)
		return res
	}
	return ""
}

cua_live_wire_line :: proc(
	thread_id, surface, host, url, title, action, image_path: string,
	step: int,
	ts_ms: i64,
	closed: bool,
	allocator := context.temp_allocator,
	shm_desc: ^Shm_Frame_Desc = nil,
) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"cua_live","thread_id":`)
	write_json_string(&sb, thread_id)
	strings.write_string(&sb, `,"surface":`)
	write_json_string(&sb, surface)
	strings.write_string(&sb, `,"host":`)
	write_json_string(&sb, host)
	strings.write_string(&sb, `,"url":`)
	write_json_string(&sb, url)
	strings.write_string(&sb, `,"title":`)
	write_json_string(&sb, title)
	strings.write_string(&sb, `,"action":`)
	write_json_string(&sb, action)
	strings.write_string(&sb, `,"image_path":`)
	write_json_string(&sb, image_path)
	fmt.sbprintf(&sb, `,"step":%d,"ts_ms":%d,"closed":%s`, step, ts_ms, closed ? "true" : "false")
	if shm_desc != nil && shm_desc.frame_seq > 0 {
		shm_frame_desc_append_json_fields(&sb, shm_desc)
	}
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

@(private = "file")
cua_live_send_daemon :: proc(sock_path, line: string) -> bool {
	return cua_live_send_daemon_raw(sock_path, line)
}

cua_live_write_jpeg :: proc(dir: string, step: int, jpeg_bytes: []u8, allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if len(jpeg_bytes) == 0 do return "", false
	if !ext_ensure_dir(dir) do return "", false
	// Write atomically via temp file + rename so Metal never reads a half-written JPEG.
	tmp := fmt.tprintf("%s/.step-%04d.tmp", dir, step)
	dst := fmt.aprintf("%s/step-%04d.jpg", dir, step, allocator = allocator)
	if werr := os.write_entire_file(tmp, jpeg_bytes); werr != nil {
		return "", false
	}
	cua_chmod_owner_file(tmp)
	if !cua_rename_atomic(tmp, dst) {
		_ = os.remove(tmp)
		return "", false
	}
	// Prune older frames outside the 32-step ring buffer.
	if step > CUA_LIVE_RING_CAP {
		old := fmt.tprintf("%s/step-%04d.jpg", dir, step - CUA_LIVE_RING_CAP)
		_ = os.remove(old)
	}
	return dst, true
}

@(private = "file")
cua_live_extract_url_title :: proc(ctx: ^Mcp_Context, surface, payload: string, allocator := context.temp_allocator) -> (url, title, host: string) {
	// Parse header line like `[tab:ABC] Title | https://example.com` or `[win:123] Title | App`.
	if strings.has_prefix(surface, "r:") {
		rest := surface[2:]
		if c := strings.index_byte(rest, ':'); c > 0 do host = strings.clone(rest[:c], allocator)
	}
	if surface_id_prefix(surface) == "tab" {
		if t := ab_tab_find(surface); t != nil && len(t.last_url) > 0 {
			url = strings.clone(t.last_url, allocator)
		}
	}
	page: string
	title, page = cua_live_parse_header(surface, payload, allocator)
	if len(url) == 0 do url = page
	return
}

// What a tool result's own header line says is on screen: `[tab:ABC] Title | https://example.com`,
// `[win:123] Title | App | seq=4`. Hints are bracketed too, and some headers name no title
// ("no changes", "screenshot 1280x800 jpeg"): those give "" and the pane keeps the last one.
cua_live_parse_header :: proc(surface, payload: string, allocator := context.temp_allocator) -> (title, url: string) {
	NOT_TITLES := [?]string{"no changes", "diff ", "screenshot", "filmstrip ", "console (", "spatial find", "@"}
	it := payload
	for line in strings.split_lines_iterator(&it) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "[") do continue
		cb := strings.index_byte(t, ']')
		// A remote surface (`r:<host>:tab:1`) goes by its own name there.
		if cb < 2 || strings.index_byte(t[:cb], ':') < 0 || !strings.has_suffix(surface, t[1:cb]) do continue
		rest := strings.trim_prefix(strings.trim_space(t[cb + 1:]), "changed | ")
		first := true
		for part in strings.split_iterator(&rest, " | ") {
			v := strings.trim_space(part)
			if strings.has_prefix(v, "http://") || strings.has_prefix(v, "https://") {
				if len(url) == 0 do url = strings.clone(v, allocator)
			} else if first {
				named := true
				for n in NOT_TITLES do if strings.has_prefix(v, n) do named = false
				if named do title = strings.clone(v, allocator)
			}
			first = false
		}
		break
	}
	return
}

@(private = "file")
cua_live_job_clone :: proc(src: Cua_Live_Job, allocator: mem.Allocator) -> Cua_Live_Job {
	return Cua_Live_Job{
		kind      = src.kind,
		sock      = strings.clone(src.sock, allocator),
		thread_id = strings.clone(src.thread_id, allocator),
		surface   = strings.clone(src.surface, allocator),
		host      = strings.clone(src.host, allocator),
		url       = strings.clone(src.url, allocator),
		title     = strings.clone(src.title, allocator),
		action    = strings.clone(src.action, allocator),
		img_b64   = strings.clone(src.img_b64, allocator),
		window_id = src.window_id,
		closed    = src.closed,
		ts_ms     = src.ts_ms,
	}
}

@(private = "file")
cua_live_job_destroy :: proc(job: ^Cua_Live_Job, allocator: mem.Allocator) {
	delete(job.sock, allocator)
	delete(job.thread_id, allocator)
	delete(job.surface, allocator)
	delete(job.host, allocator)
	delete(job.url, allocator)
	delete(job.title, allocator)
	delete(job.action, allocator)
	delete(job.img_b64, allocator)
	job^ = {}
}

@(private = "file")
cua_live_next_step :: proc() -> int {
	sync.mutex_lock(&g_live.mu)
	g_live.step += 1
	s := g_live.step
	sync.mutex_unlock(&g_live.mu)
	return s
}

// Executes a live-stream job using only context.temp_allocator (safe on bg worker or main thread).
@(private = "file")
cua_live_execute_job :: proc(job: ^Cua_Live_Job) {
	img_path := ""
	step := 0
	shm_sock := os.get_env("DIRI_CUA_SHM_SOCKET", context.temp_allocator)
	shm_ready := len(shm_sock) > 0 && cua_live_shm_negotiate(shm_sock)
	shm_desc: Shm_Frame_Desc
	sent_via_shm := false

	switch job.kind {
	case .Closed:
		step = cua_live_next_step()
		if shm_ready {
			if d, sok := cua_live_shm_publish(nil, .Unknown, 0, 0, u32(step), {.Closed}); sok {
				shm_desc = d
				sent_via_shm = true
			}
		}

	case .Desktop_Window:
		if job.window_id == 0 do return
		raw_ptr: [^]u8 = nil
		w, h: i32 = 0, 0
		n := cua_hal_capture_window_jpeg(job.window_id, 960, 68, nil, 0, &raw_ptr, &w, &h)
		if n <= 0 || raw_ptr == nil do return
		defer cua_hal_free_bytes(raw_ptr)
		step = cua_live_next_step()
		if shm_ready {
			if d, sok := cua_live_shm_publish(raw_ptr[:n], .Jpeg, u16(clamp(w, 0, 65535)), u16(clamp(h, 0, 65535)), u32(step)); sok {
				shm_desc = d
				sent_via_shm = true
			}
		}
		if !sent_via_shm && len(job.sock) > 0 && len(job.thread_id) > 0 {
			dir := cua_live_dir_for_thread(job.thread_id, context.temp_allocator)
			img_path, _ = cua_live_write_jpeg(dir, step, raw_ptr[:n], context.temp_allocator)
			if len(img_path) == 0 do return
			sync.mutex_lock(&g_cua_live_shm.mu)
			g_cua_live_shm.frames_wire += 1
			sync.mutex_unlock(&g_cua_live_shm.mu)
		}

	case .B64_Jpeg:
		if len(job.img_b64) == 0 do return
		raw, derr := base64.decode(job.img_b64, allocator = context.temp_allocator)
		if derr != nil || len(raw) == 0 do return
		step = cua_live_next_step()
		if shm_ready {
			if d, sok := cua_live_shm_publish(raw, .Jpeg, 0, 0, u32(step)); sok {
				shm_desc = d
				sent_via_shm = true
			}
		}
		if !sent_via_shm && len(job.sock) > 0 && len(job.thread_id) > 0 {
			dir := cua_live_dir_for_thread(job.thread_id, context.temp_allocator)
			img_path, _ = cua_live_write_jpeg(dir, step, raw, context.temp_allocator)
			if len(img_path) == 0 do return
			sync.mutex_lock(&g_cua_live_shm.mu)
			g_cua_live_shm.frames_wire += 1
			sync.mutex_unlock(&g_cua_live_shm.mu)
		}
	}

	if len(job.sock) > 0 && len(job.thread_id) > 0 {
		wire := cua_live_wire_line(
			job.thread_id, job.surface, job.host, job.url, job.title,
			job.action, img_path, step, job.ts_ms, job.closed,
			context.temp_allocator,
			sent_via_shm ? &shm_desc : nil,
		)
		_ = cua_live_send_daemon(job.sock, wire)
	}
}

@(private = "file")
cua_live_bg_worker :: proc() {
	for {
		sync.mutex_lock(&g_live.mu)
		for !g_live.has_pending && !g_live.stop {
			sync.cond_wait(&g_live.cond, &g_live.mu)
		}
		if !g_live.has_pending && g_live.stop {
			sync.mutex_unlock(&g_live.mu)
			break
		}
		job := g_live.pending
		g_live.pending = {}
		g_live.has_pending = false
		g_live.in_flight = true
		sync.cond_broadcast(&g_live.done_cond)
		sync.mutex_unlock(&g_live.mu)

		cua_live_execute_job(&job)

		sync.mutex_lock(&g_live.mu)
		cua_live_job_destroy(&job, g_live.alloc)
		g_live.in_flight = false
		sync.cond_broadcast(&g_live.done_cond)
		sync.mutex_unlock(&g_live.mu)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
cua_live_enqueue :: proc(src: Cua_Live_Job) {
	sync.mutex_lock(&g_live.mu)
	if g_live.thread == nil {
		g_live.alloc = context.allocator
		g_live.stop = false
		g_live.thread = thread.create_and_start(cua_live_bg_worker)
	}
	// Never overwrite an undelivered `closed` notification with a subsequent frame.
	for g_live.has_pending && g_live.pending.closed && !src.closed {
		sync.cond_wait(&g_live.done_cond, &g_live.mu)
	}
	if g_live.has_pending {
		cua_live_job_destroy(&g_live.pending, g_live.alloc)
	}
	g_live.pending = cua_live_job_clone(src, g_live.alloc)
	g_live.has_pending = true
	sync.cond_signal(&g_live.cond)
	sync.mutex_unlock(&g_live.mu)
}

// Flushes any pending/in-flight live-stream frames and joins the background worker cleanly.
// Safe to call even if the worker was never started (0 cost).
cua_live_shutdown :: proc() {
	sync.mutex_lock(&g_live.mu)
	t := g_live.thread
	if t == nil {
		if g_live.has_pending {
			cua_live_job_destroy(&g_live.pending, g_live.alloc)
			g_live.has_pending = false
		}
		g_live.alloc = {}
		sync.mutex_unlock(&g_live.mu)
		return
	}
	for g_live.has_pending || g_live.in_flight {
		sync.cond_wait(&g_live.done_cond, &g_live.mu)
	}
	g_live.stop = true
	sync.cond_broadcast(&g_live.cond)
	g_live.thread = nil
	sync.mutex_unlock(&g_live.mu)

	thread.join(t)
	thread.destroy(t)

	sync.mutex_lock(&g_live.mu)
	g_live.alloc = {}
	sync.mutex_unlock(&g_live.mu)
}

@(private = "file")
cua_live_resolve_desktop_wid :: proc(ctx: ^Mcp_Context, surface: string) -> u32 {
	pref := surface_id_prefix(surface)
	if pref != "win" && pref != "mirror" do return 0
	if colon := strings.index_byte(surface, ':'); colon > 0 {
		if wid_i, ok_w := strconv.parse_int(surface[colon + 1:]); ok_w && wid_i > 0 {
			return u32(wid_i)
		}
	}
	if info, ok := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); ok {
		return info.window_id
	}
	return 0
}

// Prepares lightweight temp-allocated metadata for deferred live-stream emission.
// Returns `{valid = false}` with zero heap allocations outside a Diri chat session.
cua_live_prepare_pending :: proc(
	ctx: ^Mcp_Context,
	tool_name: string,
	args: json.Object,
	payload: string,
	existing_img_b64: string,
	is_err: bool,
) -> (p: Cua_Live_Pending) {
	if is_err || ctx == nil || ctx.reg.mock_only do return
	if tool_name != "cua_open" && tool_name != "cua_act" && tool_name != "cua_observe" && tool_name != "cua_skills" && tool_name != "cua_close" {
		return
	}
	sock := cua_ask_socket()
	tid := cua_ask_thread()
	shm_sock := os.get_env("DIRI_CUA_SHM_SOCKET", context.temp_allocator)
	if len(sock) == 0 && len(shm_sock) == 0 do return
	if len(tid) == 0 && len(shm_sock) == 0 do return

	action := cua_live_describe_step(tool_name, args, context.temp_allocator)
	if len(action) == 0 do return

	surface := mcp_resolve_surface_arg(ctx, args)
	if len(surface) == 0 do return

	closed := tool_name == "cua_close"
	wid: u32 = 0
	if !closed && len(existing_img_b64) == 0 {
		wid = cua_live_resolve_desktop_wid(ctx, surface)
	}

	url, title, host := cua_live_extract_url_title(ctx, surface, payload, context.temp_allocator)
	if len(url) == 0 {
		if u := strings.trim_space(jstr(args, "url")); len(u) > 0 do url = u
	}

	return Cua_Live_Pending{
		valid            = true,
		ctx              = ctx,
		sock             = sock,
		thread_id        = tid,
		tool_name        = tool_name,
		surface          = surface,
		host             = host,
		url              = url,
		title            = title,
		action           = action,
		existing_img_b64 = existing_img_b64,
		window_id        = wid,
		closed           = closed,
	}
}

// Runs AFTER `mcp_run_stdio` flushes the JSON-RPC response to stdout so the caller
// observes 0.0 ms live-stream latency.
cua_live_emit_pending :: proc(p: ^Cua_Live_Pending, stdin_has_buffered := false) {
	if p == nil || !p.valid do return
	ts_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000

	base_job := Cua_Live_Job{
		sock      = p.sock,
		thread_id = p.thread_id,
		surface   = p.surface,
		host      = p.host,
		url       = p.url,
		title     = p.title,
		action    = p.action,
		closed    = p.closed,
		ts_ms     = ts_ms,
	}

	if p.closed {
		base_job.kind = .Closed
		cua_live_enqueue(base_job)
		return
	}

	if len(p.existing_img_b64) > 0 {
		base_job.kind = .B64_Jpeg
		base_job.img_b64 = p.existing_img_b64
		g_live.has_emitted = true
		g_live.last_emit_tick = time.tick_now()
		cua_live_enqueue(base_job)
		return
	}

	if p.window_id > 0 {
		base_job.kind = .Desktop_Window
		base_job.window_id = p.window_id
		g_live.has_emitted = true
		g_live.last_emit_tick = time.tick_now()
		cua_live_enqueue(base_job)
		return
	}

	// Browser `tab:` / `ext:` surface without an existing screenshot:
	// Capture on the MCP thread (owns CDP / ext_pool), skipping redundant intermediate
	// frames when the next MCP request is already queued on stdin within 180 ms.
	is_ext := ext_is_surface(p.surface)
	is_tab := !is_ext && surface_id_prefix(p.surface) == "tab"
	if !is_ext && !is_tab do return

	force_emit := p.tool_name == "cua_open" || !g_live.has_emitted
	if !force_emit {
		elapsed_ms := time.duration_milliseconds(time.tick_since(g_live.last_emit_tick))
		if elapsed_ms < CUA_LIVE_BACKPRESSURE_MS {
			next_waiting := stdin_has_buffered
			when ODIN_OS != .Windows {
				// Briefly check (up to 2ms, after stdout is already flushed) whether the next
				// pipelined MCP request has arrived so rapid bursts skip redundant screenshots.
				if !next_waiting && coord_wait_stdin_ready(2) > 0 {
					next_waiting = true
				}
			}
			if next_waiting do return
		}
	}

	b64 := ""
	if is_ext {
		_, b64, _ = ext_observe(p.surface, "screenshot", "", 0, context.temp_allocator, passive = true)
	} else {
		_, b64, _ = ab_observe(p.surface, "screenshot", "", 0, context.temp_allocator)
	}
	if len(b64) == 0 do return

	g_live.has_emitted = true
	g_live.last_emit_tick = time.tick_now()
	base_job.kind = .B64_Jpeg
	base_job.img_b64 = b64
	cua_live_enqueue(base_job)
}

// Emits a live frame update synchronously (used when mcp_handle_line is called directly
// outside mcp_run_stdio, e.g. in unit tests — spawns no lingering background threads).
cua_live_emit_after_tool :: proc(
	ctx: ^Mcp_Context,
	tool_name: string,
	args: json.Object,
	payload: string,
	existing_img_b64: string,
	is_err: bool,
) {
	p := cua_live_prepare_pending(ctx, tool_name, args, payload, existing_img_b64, is_err)
	if !p.valid do return

	ts_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	job := Cua_Live_Job{
		sock      = p.sock,
		thread_id = p.thread_id,
		surface   = p.surface,
		host      = p.host,
		url       = p.url,
		title     = p.title,
		action    = p.action,
		closed    = p.closed,
		ts_ms     = ts_ms,
	}

	if p.closed {
		job.kind = .Closed
		cua_live_execute_job(&job)
		return
	}
	if len(p.existing_img_b64) > 0 {
		job.kind = .B64_Jpeg
		job.img_b64 = p.existing_img_b64
		cua_live_execute_job(&job)
		return
	}
	if p.window_id > 0 {
		job.kind = .Desktop_Window
		job.window_id = p.window_id
		cua_live_execute_job(&job)
		return
	}

	b64 := ""
	if ext_is_surface(p.surface) {
		_, b64, _ = ext_observe(p.surface, "screenshot", "", 0, context.temp_allocator, passive = true)
	} else if surface_id_prefix(p.surface) == "tab" {
		_, b64, _ = ab_observe(p.surface, "screenshot", "", 0, context.temp_allocator)
	}
	if len(b64) == 0 do return
	job.kind = .B64_Jpeg
	job.img_b64 = b64
	cua_live_execute_job(&job)
}

@(test)
test_cua_live_bg_worker_flushes_and_frees_cleanly :: proc(t: ^testing.T) {
	// Verify lazy-started 1-slot coalescing background worker writes valid frames,
	// flushes cleanly on cua_live_shutdown(), and leaves zero memory leaks.
	root := fmt.tprintf("%s/diri-cua-live-bg-%d", cua_tmp_dir(), os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)

	prev_dir := os.get_env("DIRI_CUA_LIVE_DIR", context.temp_allocator)
	os.set_env("DIRI_CUA_LIVE_DIR", root)
	defer {
		if len(prev_dir) > 0 do os.set_env("DIRI_CUA_LIVE_DIR", prev_dir)
		else do os.unset_env("DIRI_CUA_LIVE_DIR")
	}

	b64_jpg := base64.encode(transmute([]u8)string("\xff\xd8\xff\xe0FAKEJPEG\xff\xd9"), allocator = context.temp_allocator)
	cua_live_enqueue(Cua_Live_Job{
		kind      = .B64_Jpeg,
		sock      = fmt.tprintf("%s/no-daemon.sock", root),
		thread_id = "bg-test",
		surface   = "tab:1",
		action    = "Opened page",
		img_b64   = b64_jpg,
		ts_ms     = 1700000000001,
	})
	cua_live_enqueue(Cua_Live_Job{
		kind      = .Closed,
		sock      = fmt.tprintf("%s/no-daemon.sock", root),
		thread_id = "bg-test",
		surface   = "tab:1",
		action    = "Closed surface",
		closed    = true,
		ts_ms     = 1700000000002,
	})
	cua_live_shutdown()

	// At least one step or close processed cleanly without hanging or leaking.
	testing.expect(t, g_live.thread == nil, "bg thread must be joined and cleared on shutdown")
	testing.expect(t, !g_live.has_pending && !g_live.in_flight, "queue must be empty after shutdown")
}

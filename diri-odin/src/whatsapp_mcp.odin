package diri

// Local-only WhatsApp MCP integration (`diri-whatsapp` helper binary).
//
// Everything stays on this machine under `~/.diri-odin/whatsapp/<server-id>/` (0700/0600):
//   - `diri-whatsapp pair --data-dir ...`   streams rotating QR codes until scanned
//   - `diri-whatsapp mcp --data-dir ...`    stdio MCP server + local SQLite FTS5 cache
//   - `diri-whatsapp logout --data-dir ...` unlinks the companion device and wipes local files
//
// Outgoing sends (`send_message`, `send_file`, `send_reaction`) are gated in the MCP gateway
// by the calling session's permission mode: Full access (when not tainted by an external event)
// sends directly; Ask / Auto / Auto_Edit / tainted sessions pause for a native Send / Cancel
// confirmation dialog via `mcpx_ask.odin`.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sysport/posix"

WHATSAPP_PRESET_KEY :: "whatsapp"
WHATSAPP_BINARY_NAME :: "diri-whatsapp" when ODIN_OS != .Windows else "diri-whatsapp.exe"

// ── Binary discovery & local data paths ──────────────────────────────────────

@(private = "file")
wa_is_executable :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	st, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	if st.type != .Regular do return false
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		mode := transmute(u32)st.mode
		return (mode & 0o111) != 0
	} else {
		return true
	}
}

whatsapp_helper_path :: proc(allocator := context.temp_allocator) -> (string, bool) {
	if env_bin := os.get_env("DIRI_WHATSAPP_BIN", context.temp_allocator); len(env_bin) > 0 {
		if wa_is_executable(env_bin) do return strings.clone(env_bin, allocator), true
	}
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := strings.last_index_any(exe, "/\\"); slash > 0 {
			exe_dir := exe[:slash]
			bundled := [2]string{
				fmt.tprintf("%s/whatsapp/%s", exe_dir, WHATSAPP_BINARY_NAME),
				fmt.tprintf("%s/../Resources/whatsapp/%s", exe_dir, WHATSAPP_BINARY_NAME),
			}
			for cand in bundled {
				if wa_is_executable(cand) do return strings.clone(cand, allocator), true
			}
		}
	}
	for rel in ([2]string{
		fmt.tprintf("build/whatsapp/%s", WHATSAPP_BINARY_NAME),
		fmt.tprintf("diri-odin/build/whatsapp/%s", WHATSAPP_BINARY_NAME),
	}) {
		if wa_is_executable(rel) do return strings.clone(rel, allocator), true
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		cand := fmt.tprintf("%s/.diri-odin/bin/%s", home, WHATSAPP_BINARY_NAME)
		if wa_is_executable(cand) do return strings.clone(cand, allocator), true
	}
	return "", false
}

whatsapp_data_dir :: proc(base_dir, server_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/whatsapp/%s", base_dir, server_id, allocator = allocator)
}

whatsapp_paired_meta :: proc(base_dir, server_id: string, allocator := context.temp_allocator) -> (paired: bool, phone: string, name: string) {
	path := fmt.tprintf("%s/paired.json", whatsapp_data_dir(base_dir, server_id))
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return false, "", ""
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return false, "", ""
	o, ok := v.(json.Object)
	if !ok do return false, "", ""
	jid := json_obj_str(o, "jid")
	if len(jid) == 0 do return false, "", ""
	return true, strings.clone(json_obj_str(o, "phone"), allocator), strings.clone(json_obj_str(o, "name"), allocator)
}

whatsapp_is_paired :: proc(base_dir, server_id: string) -> bool {
	p, _, _ := whatsapp_paired_meta(base_dir, server_id)
	return p
}

whatsapp_is_preset_server :: proc(s: ^Mcpx_Server) -> bool {
	return s != nil && s.preset == WHATSAPP_PRESET_KEY
}

whatsapp_is_send_tool :: proc(tool: string) -> bool {
	switch tool {
	case "send_message", "send_file", "send_reaction":
		return true
	}
	return false
}

// ── QR pairing flow ──────────────────────────────────────────────────────────

Wa_Pair_State :: struct {
	mu:        sync.Mutex,
	gen:       u64,
	active:    bool,
	server_id: string,
	status:    string, // "starting" | "qr" | ""
	qr_code:   string, // never logged
	pid:       int,
	proc_h:    os.Process,
}

g_wa_pair: Wa_Pair_State

whatsapp_pair_snapshot :: proc(allocator := context.temp_allocator) -> (active: bool, server_id, status, qr_code: string) {
	sync.mutex_guard(&g_wa_pair.mu)
	if !g_wa_pair.active do return false, "", "", ""
	return true,
		strings.clone(g_wa_pair.server_id, allocator),
		strings.clone(g_wa_pair.status, allocator),
		strings.clone(g_wa_pair.qr_code, allocator)
}

whatsapp_pair_cancel :: proc(only_server_id := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_wa_pair.mu)
	if !g_wa_pair.active || (len(only_server_id) > 0 && g_wa_pair.server_id != only_server_id) {
		sync.mutex_unlock(&g_wa_pair.mu)
		return
	}
	g_wa_pair.gen += 1
	g_wa_pair.active = false
	replace_str(&g_wa_pair.server_id, "")
	replace_str(&g_wa_pair.status, "")
	replace_str(&g_wa_pair.qr_code, "")
	pid, ph := g_wa_pair.pid, g_wa_pair.proc_h
	g_wa_pair.pid = 0
	sync.mutex_unlock(&g_wa_pair.mu)
	if pid > 0 {
		_ = os.process_kill(ph)
		_, _ = os.process_wait(ph, 2 * time.Second)
	}
	mcpx_changed()
}

@(private = "file")
Wa_Pair_Job :: struct {
	server_id: string,
	base_dir:  string,
	gen:       u64,
}

whatsapp_pair_begin_async :: proc(server_id: string) {
	context.allocator = runtime.heap_allocator()
	if len(server_id) == 0 do return
	whatsapp_pair_cancel()

	sync.mutex_lock(&g_mcpx.mu)
	base_dir := strings.clone(g_mcpx.dir)
	sync.mutex_unlock(&g_mcpx.mu)

	sync.mutex_lock(&g_wa_pair.mu)
	g_wa_pair.gen += 1
	gen := g_wa_pair.gen
	g_wa_pair.active = true
	replace_str(&g_wa_pair.server_id, server_id)
	replace_str(&g_wa_pair.status, "starting")
	replace_str(&g_wa_pair.qr_code, "")
	g_wa_pair.pid = 0
	sync.mutex_unlock(&g_wa_pair.mu)
	mcpx_changed()

	job := new(Wa_Pair_Job)
	job^ = {server_id = strings.clone(server_id), base_dir = base_dir, gen = gen}
	if thread.create_and_start_with_poly_data(job, wa_pair_thread, self_cleanup = true) == nil {
		delete(job.server_id)
		delete(job.base_dir)
		free(job)
		whatsapp_pair_cancel(server_id)
	}
}

@(private = "file")
wa_set_notice :: proc(msg: string) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_mcpx.mu)
	replace_str(&g_mcpx.notice, msg)
	sync.mutex_unlock(&g_mcpx.mu)
	mcpx_changed()
}

@(private = "file")
wa_pair_thread :: proc(job: ^Wa_Pair_Job) {
	context = runtime.default_context()
	defer {
		delete(job.server_id)
		delete(job.base_dir)
		free(job)
		free_all(context.temp_allocator)
	}

	bin, ok := whatsapp_helper_path(context.temp_allocator)
	if !ok {
		whatsapp_pair_cancel(job.server_id)
		wa_set_notice("WhatsApp helper binary isn't built yet. Run diri-odin/whatsapp/build.sh.")
		return
	}
	data_dir := whatsapp_data_dir(job.base_dir, job.server_id, context.temp_allocator)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(fmt.tprintf("%s/whatsapp", job.base_dir), context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(data_dir, context.temp_allocator))

	out_r, out_w, perr := os.pipe()
	if perr != nil {
		whatsapp_pair_cancel(job.server_id)
		wa_set_notice("Couldn't start WhatsApp pairing.")
		return
	}
	cmd := [4]string{bin, "pair", "--data-dir", data_dir}
	p, err := proc_start(os.Process_Desc{command = cmd[:], stdout = out_w})
	os.close(out_w)
	if err != nil {
		os.close(out_r)
		whatsapp_pair_cancel(job.server_id)
		wa_set_notice("Couldn't start WhatsApp pairing.")
		return
	}

	sync.mutex_lock(&g_wa_pair.mu)
	if g_wa_pair.gen != job.gen {
		sync.mutex_unlock(&g_wa_pair.mu)
		os.close(out_r)
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, 2 * time.Second)
		return
	}
	g_wa_pair.pid = p.pid
	g_wa_pair.proc_h = p
	sync.mutex_unlock(&g_wa_pair.mu)

	buf := make([dynamic]u8, 0, 4096)
	defer delete(buf)
	chunk: [4096]u8 = ---
	fd := posix.FD(os.fd(out_r))
	paired_ok := false
	err_msg := ""

	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&buf, ..chunk[:n])
		start := 0
		for i in 0 ..< len(buf) {
			if buf[i] != '\n' do continue
			line := strings.trim_space(string(buf[start:i]))
			start = i + 1
			if len(line) > 0 && line[0] == '{' {
				if v, jerr := json.parse(transmute([]u8)line, allocator = context.temp_allocator); jerr == .None {
					if o, is_o := v.(json.Object); is_o {
						switch json_obj_str(o, "state") {
						case "qr":
							code := json_obj_str(o, "code")
							sync.mutex_lock(&g_wa_pair.mu)
							if g_wa_pair.gen == job.gen {
								replace_str(&g_wa_pair.status, "qr")
								replace_str(&g_wa_pair.qr_code, code)
							}
							sync.mutex_unlock(&g_wa_pair.mu)
							mcpx_changed()
						case "paired":
							paired_ok = true
						case "timeout", "error":
							err_msg = strings.clone(json_obj_str(o, "message", "WhatsApp pairing failed."), context.temp_allocator)
						}
					}
				}
			}
			free_all(context.temp_allocator)
		}
		if start > 0 do remove_range(&buf, 0, start)
	}
	os.close(out_r)
	_, _ = os.process_wait(p, 5 * time.Second)

	sync.mutex_lock(&g_wa_pair.mu)
	mine := g_wa_pair.gen == job.gen
	if mine {
		g_wa_pair.active = false
		g_wa_pair.pid = 0
		replace_str(&g_wa_pair.server_id, "")
		replace_str(&g_wa_pair.status, "")
		replace_str(&g_wa_pair.qr_code, "")
	}
	sync.mutex_unlock(&g_wa_pair.mu)

	if mine {
		if paired_ok {
			if up := mcpx_up_find(job.server_id); up != nil do mcpx_up_reset(up)
			mcpx_check_async(job.server_id)
		} else if len(err_msg) > 0 {
			wa_set_notice(err_msg)
		}
		mcpx_changed()
	}
}

// ── Logout / wipe local data ─────────────────────────────────────────────────

@(private = "file")
Wa_Logout_Job :: struct {
	base_dir:   string,
	server_id:  string,
	remove_dir: bool,
}

whatsapp_logout_async :: proc(base_dir, server_id: string, remove_dir := false) {
	context.allocator = runtime.heap_allocator()
	whatsapp_pair_cancel(server_id)
	if up := mcpx_up_find(server_id); up != nil do mcpx_up_reset(up)
	job := new(Wa_Logout_Job)
	job^ = {base_dir = strings.clone(base_dir), server_id = strings.clone(server_id), remove_dir = remove_dir}
	if thread.create_and_start_with_poly_data(job, wa_logout_thread, self_cleanup = true) == nil {
		delete(job.base_dir)
		delete(job.server_id)
		free(job)
	}
}

@(private = "file")
wa_logout_thread :: proc(job: ^Wa_Logout_Job) {
	context = runtime.default_context()
	defer {
		delete(job.base_dir)
		delete(job.server_id)
		free(job)
		free_all(context.temp_allocator)
	}
	data_dir := whatsapp_data_dir(job.base_dir, job.server_id, context.temp_allocator)
	if bin, ok := whatsapp_helper_path(context.temp_allocator); ok && os.exists(data_dir) {
		cmd := [4]string{bin, "logout", "--data-dir", data_dir}
		if p, err := proc_start(os.Process_Desc{command = cmd[:]}); err == nil {
			_, _ = os.process_wait(p, 8 * time.Second)
		}
	}
	if job.remove_dir {
		_ = os.remove_all(data_dir)
	} else {
		_ = os.remove(fmt.tprintf("%s/paired.json", data_dir))
	}
	mcpx_changed()
}

// ── Permission-mode-aware send gating ────────────────────────────────────────

Wa_Send_Gate :: struct {
	mu:        sync.Mutex,
	refs:      int,
	done:      sync.Sema,
	resolved:  bool,
	allowed:   bool,
	reason:    string, // heap
	session:   string, // heap
	recipient: string, // heap
	action:    string, // "message" | "file" | "reaction"
	preview:   string, // heap
}

@(private = "file")
g_wa_gate_mu: sync.Mutex
@(private = "file")
g_wa_gates: [dynamic]^Wa_Send_Gate

wa_gate_release :: proc(g: ^Wa_Send_Gate) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	g.refs -= 1
	dead := g.refs <= 0
	sync.mutex_unlock(&g.mu)
	if dead {
		delete(g.reason)
		delete(g.session)
		delete(g.recipient)
		delete(g.action)
		delete(g.preview)
		free(g)
	}
}

wa_gate_finish :: proc(g: ^Wa_Send_Gate, allowed: bool, reason := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	if !g.resolved {
		g.resolved = true
		g.allowed = allowed
		if len(reason) > 0 do replace_str(&g.reason, reason)
		sync.sema_post(&g.done)
	}
	sync.mutex_unlock(&g.mu)
}

@(private = "file")
wa_send_preview :: proc(tool: string, args: json.Object) -> (recipient, action, preview: string) {
	switch tool {
	case "send_file":
		recipient = json_obj_str(args, "recipient")
		action = "file"
		fp := json_obj_str(args, "file_path")
		fname := json_obj_str(args, "filename")
		if len(fname) == 0 {
			if s := strings.last_index_any(fp, "/\\"); s >= 0 && s + 1 < len(fp) do fname = fp[s + 1:]
			else do fname = fp
		}
		cap := strings.trim_space(json_obj_str(args, "caption"))
		preview = len(cap) > 0 ? fmt.tprintf("%s — %s", fname, cap) : fname
	case "send_reaction":
		recipient = json_obj_str(args, "chat_jid")
		action = "reaction"
		emoji := json_obj_str(args, "emoji")
		preview = len(emoji) > 0 ? emoji : "(remove reaction)"
	case:
		recipient = json_obj_str(args, "recipient")
		action = "message"
		preview = json_obj_str(args, "text")
	}
	if len(preview) > 500 do preview = fmt.tprintf("%s…", preview[:500])
	return
}

// Called from a gateway thread before forwarding a WhatsApp write tool upstream.
// Returns (true, "") when permitted, or (false, reason) when denied.
whatsapp_gate_tool_call :: proc(session, server_id, tool: string, args: json.Object) -> (allowed: bool, reason: string) {
	if !whatsapp_is_send_tool(tool) do return true, ""
	is_wa := false
	sync.mutex_lock(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && whatsapp_is_preset_server(srv) do is_wa = true
	sync.mutex_unlock(&g_mcpx.mu)
	if !is_wa do return true, ""

	// Daemon loop must be running to inspect thread permission mode and prompt the user.
	if g_mcpx.main_w <= 0 do return false, "Diri daemon is unavailable to verify WhatsApp send permission."

	rec, act, prev := wa_send_preview(tool, args)
	context.allocator = runtime.heap_allocator()
	g := new(Wa_Send_Gate)
	g.refs = 2 // gateway + daemon queue
	g.session = strings.clone(session)
	g.recipient = strings.clone(rec)
	g.action = strings.clone(act)
	g.preview = strings.clone(prev)

	sync.mutex_lock(&g_wa_gate_mu)
	append(&g_wa_gates, g)
	sync.mutex_unlock(&g_wa_gate_mu)
	phone_wake_fd(g_mcpx.main_w)

	waited := sync.sema_wait_with_timeout(&g.done, MCPX_ASK_WAIT_MS * time.Millisecond)
	sync.mutex_lock(&g.mu)
	ok := waited && g.resolved && g.allowed
	why := strings.clone(g.reason, context.temp_allocator)
	if !waited && !g.resolved {
		g.resolved = true
		why = "Timed out waiting for confirmation in Diri."
	}
	sync.mutex_unlock(&g.mu)
	wa_gate_release(g)
	if !ok && len(why) == 0 do why = "Cancelled by the user."
	return ok, why
}

// Effective permission decision for a session on the daemon thread.
whatsapp_session_needs_approval :: proc(d: ^Daemon, session: string) -> bool {
	if d == nil do return true
	if ti := store_find_thread(&d.state, session); ti >= 0 {
		th := &d.state.threads[ti]
		if len(th.taint_source) > 0 do return true // untrusted external event always asks
		prov := model_spec_by_id(th.model_id).provider
		eff := perm_mode_effective(prov, perm_mode_for_thread(&d.state, th))
		return eff != .Full
	}
	// Unknown / terminal session without explicit Full thread mode: ask to be safe.
	return true
}

// ── Incoming WhatsApp events queue (MCP reader thread → daemon loop) ─────────

@(private = "file")
g_wa_ev_mu: sync.Mutex
@(private = "file")
g_wa_ev_queue: [dynamic]string

whatsapp_enqueue_incoming_event :: proc(params_json: string) {
	if len(params_json) == 0 do return
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_wa_ev_mu)
	if len(g_wa_ev_queue) < 256 {
		append(&g_wa_ev_queue, strings.clone(params_json))
	}
	sync.mutex_unlock(&g_wa_ev_mu)
	if g_mcpx.main_w > 0 do phone_wake_fd(g_mcpx.main_w)
}

// Called from mcpx_daemon_tick on the daemon thread.
whatsapp_daemon_tick :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator()

	// 1. Process pending WhatsApp send permission checks.
	for {
		sync.mutex_lock(&g_wa_gate_mu)
		if len(g_wa_gates) == 0 {
			sync.mutex_unlock(&g_wa_gate_mu)
			break
		}
		g := g_wa_gates[0]
		ordered_remove(&g_wa_gates, 0)
		sync.mutex_unlock(&g_wa_gate_mu)

		if !whatsapp_session_needs_approval(d, g.session) {
			wa_gate_finish(g, true)
			wa_gate_release(g)
			continue
		}
		mcpx_ask_queue_whatsapp_send(d, g)
	}

	// 2. Drain incoming WhatsApp events into the reactive Events engine.
	for {
		sync.mutex_lock(&g_wa_ev_mu)
		if len(g_wa_ev_queue) == 0 {
			sync.mutex_unlock(&g_wa_ev_mu)
			break
		}
		raw := g_wa_ev_queue[0]
		ordered_remove(&g_wa_ev_queue, 0)
		sync.mutex_unlock(&g_wa_ev_mu)
		events_ingest_whatsapp_json(d, raw)
		delete(raw)
	}
}

// True if any enabled Events source of kind .WhatsApp is active (keeps the MCP helper alive).
whatsapp_has_active_events :: proc() -> bool {
	return sync.atomic_load(&g_wa_events_listening)
}

whatsapp_set_events_listening :: proc(on: bool) {
	sync.atomic_store(&g_wa_events_listening, on)
}

g_wa_events_listening: bool

// Find the first enabled & paired WhatsApp MCP server id (used by Events).
whatsapp_find_paired_server_id :: proc(allocator := context.temp_allocator) -> (string, bool) {
	sync.mutex_lock(&g_mcpx.mu)
	dir := strings.clone(g_mcpx.dir, context.temp_allocator)
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for &srv in g_mcpx.cfg.servers {
		if srv.enabled && whatsapp_is_preset_server(&srv) {
			append(&ids, strings.clone(srv.id, context.temp_allocator))
		}
	}
	sync.mutex_unlock(&g_mcpx.mu)
	for id in ids {
		if whatsapp_is_paired(dir, id) do return strings.clone(id, allocator), true
	}
	return "", false
}

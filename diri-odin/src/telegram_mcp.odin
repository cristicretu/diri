package diri

// Local-only Telegram MCP integration (`diri-telegram` helper binary).
//
// Everything stays on this machine under `~/.diri-odin/telegram/<server-id>/` (0700/0600):
//   - `diri-telegram pair --data-dir ...`   streams rotating MTProto QR codes (and optional 2FA password prompt)
//   - `diri-telegram mcp --data-dir ...`    stdio MCP server + local SQLite FTS5 cache
//   - `diri-telegram logout --data-dir ...` calls auth.logOut and wipes local session, DB, and media
//
// Credentials (`TELEGRAM_API_ID`, `TELEGRAM_API_HASH`) are stored only in `mcp-secrets.json` (0600)
// or read from process env (`DIRI_TELEGRAM_API_ID`, `DIRI_TELEGRAM_API_HASH`) and passed via child
// environment variables (never CLI argv, never logged).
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

TELEGRAM_PRESET_KEY  :: "telegram"
TELEGRAM_BINARY_NAME :: "diri-telegram" when ODIN_OS != .Windows else "diri-telegram.exe"
TELEGRAM_APPS_URL    :: "https://my.telegram.org/apps"

// ── Binary discovery, credentials & local data paths ─────────────────────────

@(private = "file")
tg_is_executable :: proc(path: string) -> bool {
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

telegram_helper_path :: proc(allocator := context.temp_allocator) -> (string, bool) {
	if env_bin := os.get_env("DIRI_TELEGRAM_BIN", context.temp_allocator); len(env_bin) > 0 {
		if tg_is_executable(env_bin) do return strings.clone(env_bin, allocator), true
	}
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := strings.last_index_any(exe, "/\\"); slash > 0 {
			exe_dir := exe[:slash]
			bundled := [2]string{
				fmt.tprintf("%s/telegram/%s", exe_dir, TELEGRAM_BINARY_NAME),
				fmt.tprintf("%s/../Resources/telegram/%s", exe_dir, TELEGRAM_BINARY_NAME),
			}
			for cand in bundled {
				if tg_is_executable(cand) do return strings.clone(cand, allocator), true
			}
		}
	}
	for rel in ([2]string{
		fmt.tprintf("build/telegram/%s", TELEGRAM_BINARY_NAME),
		fmt.tprintf("diri-odin/build/telegram/%s", TELEGRAM_BINARY_NAME),
	}) {
		if tg_is_executable(rel) do return strings.clone(rel, allocator), true
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		cand := fmt.tprintf("%s/.diri-odin/bin/%s", home, TELEGRAM_BINARY_NAME)
		if tg_is_executable(cand) do return strings.clone(cand, allocator), true
	}
	return "", false
}

telegram_data_dir :: proc(base_dir, server_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/telegram/%s", base_dir, server_id, allocator = allocator)
}

telegram_paired_meta :: proc(base_dir, server_id: string, allocator := context.temp_allocator) -> (paired: bool, username, phone, name: string) {
	path := fmt.tprintf("%s/paired.json", telegram_data_dir(base_dir, server_id))
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return false, "", "", ""
	v, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return false, "", "", ""
	o, ok := v.(json.Object)
	if !ok do return false, "", "", ""
	uid := json_obj_i64(o, "user_id")
	if uid == 0 do return false, "", "", ""
	return true,
		strings.clone(json_obj_str(o, "username"), allocator),
		strings.clone(json_obj_str(o, "phone"), allocator),
		strings.clone(json_obj_str(o, "name"), allocator)
}

telegram_is_paired :: proc(base_dir, server_id: string) -> bool {
	p, _, _, _ := telegram_paired_meta(base_dir, server_id)
	return p
}

telegram_is_preset_server :: proc(s: ^Mcpx_Server) -> bool {
	return s != nil && s.preset == TELEGRAM_PRESET_KEY
}

telegram_is_send_tool :: proc(tool: string) -> bool {
	switch tool {
	case "send_message", "send_file", "send_reaction":
		return true
	}
	return false
}

// Reads Telegram API ID & hash from server secrets (mcp-secrets.json), falling back to process env.
telegram_server_credentials :: proc(server_id: string, allocator := context.temp_allocator) -> (api_id, api_hash: string, ok: bool) {
	id_val, hash_val := "", ""
	for pair in mcpx_server_env(server_id) {
		switch pair.key {
		case "TELEGRAM_API_ID", "DIRI_TELEGRAM_API_ID":
			if len(pair.value) > 0 do id_val = pair.value
		case "TELEGRAM_API_HASH", "DIRI_TELEGRAM_API_HASH":
			if len(pair.value) > 0 do hash_val = pair.value
		}
	}
	if len(id_val) == 0 do id_val = strings.trim_space(os.get_env("DIRI_TELEGRAM_API_ID", context.temp_allocator))
	if len(hash_val) == 0 do hash_val = strings.trim_space(os.get_env("DIRI_TELEGRAM_API_HASH", context.temp_allocator))
	if len(id_val) == 0 || len(hash_val) == 0 do return "", "", false
	return strings.clone(id_val, allocator), strings.clone(hash_val, allocator), true
}

telegram_has_credentials :: proc(server_id: string) -> bool {
	_, _, ok := telegram_server_credentials(server_id)
	return ok
}

// Variant for callers already holding `g_mcpx.mu`.
telegram_server_credentials_locked :: proc(s: ^Mcpx_Service, server_id: string, allocator := context.temp_allocator) -> (api_id, api_hash: string, ok: bool) {
	id_val, hash_val := "", ""
	if sec := mcpx_secret_for(&s.secrets, server_id); sec != nil {
		for e in sec.env {
			switch e.key {
			case "TELEGRAM_API_ID", "DIRI_TELEGRAM_API_ID":
				if len(e.value) > 0 do id_val = e.value
			case "TELEGRAM_API_HASH", "DIRI_TELEGRAM_API_HASH":
				if len(e.value) > 0 do hash_val = e.value
			}
		}
	}
	if len(id_val) == 0 do id_val = strings.trim_space(os.get_env("DIRI_TELEGRAM_API_ID", context.temp_allocator))
	if len(hash_val) == 0 do hash_val = strings.trim_space(os.get_env("DIRI_TELEGRAM_API_HASH", context.temp_allocator))
	if len(id_val) == 0 || len(hash_val) == 0 do return "", "", false
	return strings.clone(id_val, allocator), strings.clone(hash_val, allocator), true
}

telegram_has_credentials_locked :: proc(s: ^Mcpx_Service, server_id: string) -> bool {
	_, _, ok := telegram_server_credentials_locked(s, server_id, context.temp_allocator)
	return ok
}

// Appends DIRI_TELEGRAM_API_ID and DIRI_TELEGRAM_API_HASH into a child env slice (overriding prior values).
telegram_child_env_with_creds :: proc(api_id, api_hash: string, has_creds: bool, allocator := context.temp_allocator) -> []string {
	env, _ := os.environ(context.temp_allocator)
	full := make([dynamic]string, 0, len(env) + 4, allocator)
	for kv in env {
		if has_creds && (strings.has_prefix(kv, "DIRI_TELEGRAM_API_ID=") || strings.has_prefix(kv, "DIRI_TELEGRAM_API_HASH=")) {
			continue
		}
		append(&full, strings.clone(kv, allocator))
	}
	if has_creds {
		append(&full, fmt.aprintf("DIRI_TELEGRAM_API_ID=%s", api_id, allocator = allocator))
		append(&full, fmt.aprintf("DIRI_TELEGRAM_API_HASH=%s", api_hash, allocator = allocator))
	}
	return full[:]
}

telegram_child_env :: proc(server_id: string, allocator := context.temp_allocator) -> []string {
	api_id, api_hash, has_creds := telegram_server_credentials(server_id, context.temp_allocator)
	return telegram_child_env_with_creds(api_id, api_hash, has_creds, allocator)
}

// ── QR pairing + 2FA Cloud Password flow ─────────────────────────────────────

Tg_Pair_State :: struct {
	mu:        sync.Mutex,
	gen:       u64,
	active:    bool,
	server_id: string,
	status:    string, // "starting" | "qr" | "password_needed" | ""
	qr_code:   string, // never logged
	hint:      string,
	err_msg:   string,
	pid:       int,
	proc_h:    os.Process,
	stdin_w:   ^os.File,
}

g_tg_pair: Tg_Pair_State

telegram_pair_snapshot :: proc(allocator := context.temp_allocator) -> (active: bool, server_id, status, qr_code, hint, err_msg: string) {
	sync.mutex_guard(&g_tg_pair.mu)
	if !g_tg_pair.active do return false, "", "", "", "", ""
	return true,
		strings.clone(g_tg_pair.server_id, allocator),
		strings.clone(g_tg_pair.status, allocator),
		strings.clone(g_tg_pair.qr_code, allocator),
		strings.clone(g_tg_pair.hint, allocator),
		strings.clone(g_tg_pair.err_msg, allocator)
}

telegram_pair_cancel :: proc(only_server_id := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_tg_pair.mu)
	if !g_tg_pair.active || (len(only_server_id) > 0 && g_tg_pair.server_id != only_server_id) {
		sync.mutex_unlock(&g_tg_pair.mu)
		return
	}
	g_tg_pair.gen += 1
	g_tg_pair.active = false
	replace_str(&g_tg_pair.server_id, "")
	replace_str(&g_tg_pair.status, "")
	replace_str(&g_tg_pair.qr_code, "")
	replace_str(&g_tg_pair.hint, "")
	replace_str(&g_tg_pair.err_msg, "")
	pid, ph := g_tg_pair.pid, g_tg_pair.proc_h
	g_tg_pair.pid = 0
	sw := g_tg_pair.stdin_w
	g_tg_pair.stdin_w = nil
	sync.mutex_unlock(&g_tg_pair.mu)
	if sw != nil do os.close(sw)
	if pid > 0 {
		_ = os.process_kill(ph)
		_, _ = os.process_wait(ph, 2 * time.Second)
	}
	mcpx_changed()
}

// Writes the user's 2FA Cloud Password to the running `diri-telegram pair` stdin pipe. Never logged.
telegram_pair_submit_password :: proc(server_id, password: string) -> bool {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_tg_pair.mu)
	if !g_tg_pair.active || (len(server_id) > 0 && g_tg_pair.server_id != server_id) || g_tg_pair.stdin_w == nil {
		sync.mutex_unlock(&g_tg_pair.mu)
		return false
	}
	line := fmt.tprintf("%s\n", strings.trim_right(password, "\r\n"))
	_, werr := os.write(g_tg_pair.stdin_w, transmute([]u8)line)
	if werr == nil {
		replace_str(&g_tg_pair.status, "starting")
		replace_str(&g_tg_pair.err_msg, "")
	}
	sync.mutex_unlock(&g_tg_pair.mu)
	if werr == nil do mcpx_changed()
	return werr == nil
}

@(private = "file")
Tg_Pair_Job :: struct {
	server_id: string,
	base_dir:  string,
	gen:       u64,
}

telegram_pair_begin_async :: proc(server_id: string) {
	context.allocator = runtime.heap_allocator()
	if len(server_id) == 0 do return
	whatsapp_pair_cancel()
	telegram_pair_cancel()

	sync.mutex_lock(&g_mcpx.mu)
	base_dir := strings.clone(g_mcpx.dir)
	sync.mutex_unlock(&g_mcpx.mu)

	sync.mutex_lock(&g_tg_pair.mu)
	g_tg_pair.gen += 1
	gen := g_tg_pair.gen
	g_tg_pair.active = true
	replace_str(&g_tg_pair.server_id, server_id)
	replace_str(&g_tg_pair.status, "starting")
	replace_str(&g_tg_pair.qr_code, "")
	replace_str(&g_tg_pair.hint, "")
	replace_str(&g_tg_pair.err_msg, "")
	g_tg_pair.pid = 0
	g_tg_pair.stdin_w = nil
	sync.mutex_unlock(&g_tg_pair.mu)
	mcpx_changed()

	job := new(Tg_Pair_Job)
	job^ = {server_id = strings.clone(server_id), base_dir = base_dir, gen = gen}
	if thread.create_and_start_with_poly_data(job, tg_pair_thread, self_cleanup = true) == nil {
		delete(job.server_id)
		delete(job.base_dir)
		free(job)
		telegram_pair_cancel(server_id)
	}
}

@(private = "file")
tg_set_notice :: proc(msg: string) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_mcpx.mu)
	replace_str(&g_mcpx.notice, msg)
	sync.mutex_unlock(&g_mcpx.mu)
	mcpx_changed()
}

@(private = "file")
tg_pair_thread :: proc(job: ^Tg_Pair_Job) {
	context = runtime.default_context()
	defer {
		delete(job.server_id)
		delete(job.base_dir)
		free(job)
		free_all(context.temp_allocator)
	}

	bin, ok := telegram_helper_path(context.temp_allocator)
	if !ok {
		telegram_pair_cancel(job.server_id)
		tg_set_notice("Telegram helper binary isn't built yet. Run diri-odin/telegram/build.sh.")
		return
	}
	data_dir := telegram_data_dir(job.base_dir, job.server_id, context.temp_allocator)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(fmt.tprintf("%s/telegram", job.base_dir), context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(data_dir, context.temp_allocator))

	in_r, in_w, perr1 := os.pipe()
	if perr1 != nil {
		telegram_pair_cancel(job.server_id)
		tg_set_notice("Couldn't start Telegram pairing.")
		return
	}
	out_r, out_w, perr2 := os.pipe()
	if perr2 != nil {
		os.close(in_r)
		os.close(in_w)
		telegram_pair_cancel(job.server_id)
		tg_set_notice("Couldn't start Telegram pairing.")
		return
	}
	cmd := [4]string{bin, "pair", "--data-dir", data_dir}
	env := telegram_child_env(job.server_id, context.temp_allocator)
	p, err := proc_start(os.Process_Desc{command = cmd[:], env = env, stdin = in_r, stdout = out_w})
	os.close(in_r)
	os.close(out_w)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		telegram_pair_cancel(job.server_id)
		tg_set_notice("Couldn't start Telegram pairing.")
		return
	}

	sync.mutex_lock(&g_tg_pair.mu)
	if g_tg_pair.gen != job.gen {
		sync.mutex_unlock(&g_tg_pair.mu)
		os.close(in_w)
		os.close(out_r)
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, 2 * time.Second)
		return
	}
	g_tg_pair.pid = p.pid
	g_tg_pair.proc_h = p
	g_tg_pair.stdin_w = in_w
	sync.mutex_unlock(&g_tg_pair.mu)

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
							sync.mutex_lock(&g_tg_pair.mu)
							if g_tg_pair.gen == job.gen {
								replace_str(&g_tg_pair.status, "qr")
								replace_str(&g_tg_pair.qr_code, code)
								replace_str(&g_tg_pair.hint, "")
								replace_str(&g_tg_pair.err_msg, "")
							}
							sync.mutex_unlock(&g_tg_pair.mu)
							mcpx_changed()
						case "password_needed":
							hint := json_obj_str(o, "hint")
							perr := json_obj_str(o, "error")
							sync.mutex_lock(&g_tg_pair.mu)
							if g_tg_pair.gen == job.gen {
								replace_str(&g_tg_pair.status, "password_needed")
								replace_str(&g_tg_pair.qr_code, "")
								replace_str(&g_tg_pair.hint, hint)
								replace_str(&g_tg_pair.err_msg, perr)
							}
							sync.mutex_unlock(&g_tg_pair.mu)
							mcpx_changed()
						case "paired":
							paired_ok = true
						case "timeout", "error":
							err_msg = strings.clone(json_obj_str(o, "message", "Telegram pairing failed."), context.temp_allocator)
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

	sw_close: ^os.File = nil
	sync.mutex_lock(&g_tg_pair.mu)
	mine := g_tg_pair.gen == job.gen
	if mine {
		g_tg_pair.active = false
		g_tg_pair.pid = 0
		sw_close = g_tg_pair.stdin_w
		g_tg_pair.stdin_w = nil
		replace_str(&g_tg_pair.server_id, "")
		replace_str(&g_tg_pair.status, "")
		replace_str(&g_tg_pair.qr_code, "")
		replace_str(&g_tg_pair.hint, "")
		replace_str(&g_tg_pair.err_msg, "")
	}
	sync.mutex_unlock(&g_tg_pair.mu)
	if sw_close != nil do os.close(sw_close)

	if mine {
		if paired_ok {
			if up := mcpx_up_find(job.server_id); up != nil do mcpx_up_reset(up)
			mcpx_check_async(job.server_id)
		} else if len(err_msg) > 0 {
			tg_set_notice(err_msg)
		}
		mcpx_changed()
	}
}

// ── Logout / wipe local data ─────────────────────────────────────────────────

@(private = "file")
Tg_Logout_Job :: struct {
	base_dir:   string,
	server_id:  string,
	api_id:     string,
	api_hash:   string,
	remove_dir: bool,
}

telegram_logout_async :: proc(base_dir, server_id: string, remove_dir := false, api_id := "", api_hash := "") {
	context.allocator = runtime.heap_allocator()
	telegram_pair_cancel(server_id)
	if up := mcpx_up_find(server_id); up != nil do mcpx_up_reset(up)
	snap_id, snap_hash := api_id, api_hash
	if len(snap_id) == 0 || len(snap_hash) == 0 {
		if cid, chash, ok := telegram_server_credentials(server_id, context.temp_allocator); ok {
			snap_id, snap_hash = cid, chash
		}
	}
	job := new(Tg_Logout_Job)
	job^ = {
		base_dir   = strings.clone(base_dir),
		server_id  = strings.clone(server_id),
		api_id     = strings.clone(snap_id),
		api_hash   = strings.clone(snap_hash),
		remove_dir = remove_dir,
	}
	if thread.create_and_start_with_poly_data(job, tg_logout_thread, self_cleanup = true) == nil {
		delete(job.base_dir)
		delete(job.server_id)
		delete(job.api_id)
		delete(job.api_hash)
		free(job)
	}
}

@(private = "file")
tg_logout_thread :: proc(job: ^Tg_Logout_Job) {
	context = runtime.default_context()
	defer {
		delete(job.base_dir)
		delete(job.server_id)
		delete(job.api_id)
		delete(job.api_hash)
		free(job)
		free_all(context.temp_allocator)
	}
	data_dir := telegram_data_dir(job.base_dir, job.server_id, context.temp_allocator)
	if bin, ok := telegram_helper_path(context.temp_allocator); ok && os.exists(data_dir) {
		cmd := [4]string{bin, "logout", "--data-dir", data_dir}
		has_creds := len(job.api_id) > 0 && len(job.api_hash) > 0
		env := telegram_child_env_with_creds(job.api_id, job.api_hash, has_creds, context.temp_allocator)
		if p, err := proc_start(os.Process_Desc{command = cmd[:], env = env}); err == nil {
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

Tg_Send_Gate :: struct {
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
g_tg_gate_mu: sync.Mutex
@(private = "file")
g_tg_gates: [dynamic]^Tg_Send_Gate

tg_gate_release :: proc(g: ^Tg_Send_Gate) {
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

tg_gate_finish :: proc(g: ^Tg_Send_Gate, allowed: bool, reason := "") {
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
tg_send_preview :: proc(tool: string, args: json.Object, resolved_recipient: string) -> (recipient, action, preview: string) {
	recipient = resolved_recipient
	switch tool {
	case "send_file":
		if len(recipient) == 0 do recipient = json_obj_str(args, "recipient")
		action = "file"
		fp := json_obj_str(args, "file_path")
		fname := strings.trim_space(json_obj_str(args, "filename"))
		base := fp
		if s := strings.last_index_any(fp, "/\\"); s >= 0 && s + 1 < len(fp) do base = fp[s + 1:]
		file_label := fp
		if len(fname) > 0 && fname != base && fname != fp {
			file_label = fmt.tprintf("%s (as %s)", fp, fname)
		}
		cap := strings.trim_space(json_obj_str(args, "caption"))
		preview = len(cap) > 0 ? fmt.tprintf("%s — %s", file_label, cap) : file_label
	case "send_reaction":
		if len(recipient) == 0 do recipient = json_obj_str(args, "chat_id")
		action = "reaction"
		emoji := json_obj_str(args, "emoji")
		preview = len(emoji) > 0 ? emoji : "(remove reaction)"
	case:
		if len(recipient) == 0 do recipient = json_obj_str(args, "recipient")
		action = "message"
		preview = json_obj_str(args, "text")
	}
	if len(preview) > 500 do preview = fmt.tprintf("%s…", preview[:500])
	return
}

// Resolves a Telegram recipient name, @username, phone number, or chat_id through the running
// helper so ambiguous names fail before prompting and approval is bound to an exact chat_id.
telegram_resolve_send_recipient :: proc(
	up: ^Mcpx_Up,
	raw_recipient: string,
	allocator := context.temp_allocator,
) -> (chat_id, label, err_msg: string, ok: bool) {
	raw := strings.trim_space(raw_recipient)
	if len(raw) == 0 do return "", "", strings.clone("recipient is required", allocator), false

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"recipient":`)
	json_write_str(&sb, raw)
	strings.write_byte(&sb, '}')
	resp, merr, detail := mcpx_up_request(up, "diri/resolve_recipient", strings.to_string(sb), timeout_ms = 5000)
	defer delete(resp, runtime.heap_allocator())
	if merr != .None {
		return "", "", strings.clone(len(detail) > 0 ? detail : "Could not reach Telegram helper to resolve recipient.", allocator), false
	}

	v, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, is_obj := v.(json.Object)
	if perr != .None || !is_obj {
		return "", "", strings.clone("Invalid recipient resolution response from Telegram helper.", allocator), false
	}
	if eo, has_err := ro["error"].(json.Object); has_err {
		msg := json_obj_str(eo, "message", "Could not resolve Telegram recipient.")
		return "", "", strings.clone(msg, allocator), false
	}
	res, has_res := ro["result"].(json.Object)
	if !has_res {
		return "", "", strings.clone("Could not resolve Telegram recipient.", allocator), false
	}
	resolved_id := strings.trim_space(json_obj_str(res, "chat_id"))
	if len(resolved_id) == 0 {
		return "", "", strings.clone("Could not resolve Telegram recipient.", allocator), false
	}
	display := strings.trim_space(json_obj_str(res, "display_name"))
	lbl := (len(display) > 0 && display != resolved_id) ? fmt.tprintf("%s (%s)", display, resolved_id) : resolved_id
	return strings.clone(resolved_id, allocator), strings.clone(lbl, allocator), "", true
}

@(private = "file")
tg_rewrite_tool_params_recipient :: proc(tool: string, args: json.Object, rec_key, resolved_id: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"name":`)
	json_write_str(&sb, tool)
	strings.write_string(&sb, `,"arguments":{`)
	json_write_str(&sb, rec_key)
	strings.write_byte(&sb, ':')
	json_write_str(&sb, resolved_id)
	for k, _ in args {
		if k == rec_key do continue
		raw_val := mcpx_raw(args, k)
		if len(raw_val) == 0 do continue
		strings.write_byte(&sb, ',')
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, raw_val)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// Called from a gateway thread before forwarding a Telegram write tool upstream.
// Resolves the recipient to an exact chat_id, prompts when required by session permission mode,
// and returns rewritten `tools/call` params bound to that approved chat_id.
telegram_gate_tool_call :: proc(
	session, server_id, tool: string,
	args: json.Object,
	raw_params: string,
) -> (allowed: bool, rewritten_params: string, reason: string) {
	if !telegram_is_send_tool(tool) do return true, raw_params, ""
	is_tg := false
	sync.mutex_lock(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && telegram_is_preset_server(srv) do is_tg = true
	sync.mutex_unlock(&g_mcpx.mu)
	if !is_tg do return true, raw_params, ""

	if g_mcpx.main_w <= 0 do return false, "", "Diri daemon is unavailable to verify Telegram send permission."

	rec_key := tool == "send_reaction" ? "chat_id" : "recipient"
	raw_rec := json_obj_str(args, rec_key)
	resolved_id, resolved_label, resolve_err, ok_res := telegram_resolve_send_recipient(mcpx_up_for(server_id), raw_rec)
	if !ok_res do return false, "", resolve_err

	bound_params := tg_rewrite_tool_params_recipient(tool, args, rec_key, resolved_id)
	rec, act, prev := tg_send_preview(tool, args, resolved_label)
	context.allocator = runtime.heap_allocator()
	g := new(Tg_Send_Gate)
	g.refs = 2 // gateway + daemon queue
	g.session = strings.clone(session)
	g.recipient = strings.clone(rec)
	g.action = strings.clone(act)
	g.preview = strings.clone(prev)

	sync.mutex_lock(&g_tg_gate_mu)
	append(&g_tg_gates, g)
	sync.mutex_unlock(&g_tg_gate_mu)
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
	tg_gate_release(g)
	if !ok && len(why) == 0 do why = "Cancelled by the user."
	return ok, ok ? bound_params : "", why
}

// Effective permission decision for a session on the daemon thread.
telegram_session_needs_approval :: proc(d: ^Daemon, session: string) -> bool {
	if d == nil do return true
	if ti := store_find_thread(&d.state, session); ti >= 0 {
		th := &d.state.threads[ti]
		if len(th.taint_source) > 0 do return true // untrusted external event always asks
		prov := model_spec_by_id(th.model_id).provider
		eff := perm_mode_effective(prov, perm_mode_for_thread(&d.state, th))
		return eff != .Full
	}
	return true
}

// ── Incoming Telegram events queue (MCP reader thread → daemon loop) ─────────

@(private = "file")
Tg_Incoming_Event :: struct {
	server_id: string,
	raw_json:  string,
}

@(private = "file")
g_tg_ev_mu: sync.Mutex
@(private = "file")
g_tg_ev_queue: [dynamic]Tg_Incoming_Event

telegram_enqueue_incoming_event :: proc(server_id, params_json: string) {
	if len(params_json) == 0 do return
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_tg_ev_mu)
	if len(g_tg_ev_queue) < 256 {
		append(&g_tg_ev_queue, Tg_Incoming_Event{
			server_id = strings.clone(server_id),
			raw_json  = strings.clone(params_json),
		})
	}
	sync.mutex_unlock(&g_tg_ev_mu)
	if g_mcpx.main_w > 0 do phone_wake_fd(g_mcpx.main_w)
}

// Called from mcpx_daemon_tick on the daemon thread.
telegram_daemon_tick :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator()

	// 1. Process pending Telegram send permission checks.
	for {
		sync.mutex_lock(&g_tg_gate_mu)
		if len(g_tg_gates) == 0 {
			sync.mutex_unlock(&g_tg_gate_mu)
			break
		}
		g := g_tg_gates[0]
		ordered_remove(&g_tg_gates, 0)
		sync.mutex_unlock(&g_tg_gate_mu)

		if !telegram_session_needs_approval(d, g.session) {
			tg_gate_finish(g, true)
			tg_gate_release(g)
			continue
		}
		mcpx_ask_queue_telegram_send(d, g)
	}

	// 2. Drain incoming Telegram events into the reactive Events engine.
	for {
		sync.mutex_lock(&g_tg_ev_mu)
		if len(g_tg_ev_queue) == 0 {
			sync.mutex_unlock(&g_tg_ev_mu)
			break
		}
		ev := g_tg_ev_queue[0]
		ordered_remove(&g_tg_ev_queue, 0)
		sync.mutex_unlock(&g_tg_ev_mu)
		events_ingest_telegram_json(d, ev.server_id, ev.raw_json)
		delete(ev.server_id)
		delete(ev.raw_json)
	}
}

g_tg_events_listening: bool

telegram_has_active_events :: proc() -> bool {
	return sync.atomic_load(&g_tg_events_listening)
}

telegram_set_events_listening :: proc(on: bool) {
	sync.atomic_store(&g_tg_events_listening, on)
}

telegram_server_meta :: proc(server_id: string, allocator := context.temp_allocator) -> (slug, name: string, ok: bool) {
	if len(server_id) == 0 do return "", "", false
	sync.mutex_guard(&g_mcpx.mu)
	if srv := mcpx_find(&g_mcpx.cfg, server_id); srv != nil && telegram_is_preset_server(srv) {
		return strings.clone(srv.slug, allocator), strings.clone(srv.name, allocator), true
	}
	return "", "", false
}

telegram_list_paired_server_ids :: proc(allocator := context.temp_allocator) -> []string {
	sync.mutex_lock(&g_mcpx.mu)
	dir := strings.clone(g_mcpx.dir, context.temp_allocator)
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for &srv in g_mcpx.cfg.servers {
		if srv.enabled && telegram_is_preset_server(&srv) {
			append(&ids, strings.clone(srv.id, context.temp_allocator))
		}
	}
	sync.mutex_unlock(&g_mcpx.mu)
	out := make([dynamic]string, 0, len(ids), allocator)
	for id in ids {
		if telegram_is_paired(dir, id) do append(&out, strings.clone(id, allocator))
	}
	return out[:]
}

telegram_find_paired_server_id :: proc(allocator := context.temp_allocator) -> (string, bool) {
	ids := telegram_list_paired_server_ids(context.temp_allocator)
	if len(ids) == 0 do return "", false
	return strings.clone(ids[0], allocator), true
}

// Resolve a Telegram MCP server ID for an outbound Events reply.
// Matches an explicit server ID, slug, or display name first; fails closed if multiple accounts
// are paired and the hint doesn't uniquely identify one.
telegram_resolve_server_id :: proc(hint: string, allocator := context.temp_allocator) -> (id: string, ok: bool, err_msg: string) {
	Tg_Entry :: struct {
		id, slug, name: string,
		enabled:        bool,
	}
	sync.mutex_lock(&g_mcpx.mu)
	dir := strings.clone(g_mcpx.dir, context.temp_allocator)
	entries := make([dynamic]Tg_Entry, 0, 4, context.temp_allocator)
	for &srv in g_mcpx.cfg.servers {
		if telegram_is_preset_server(&srv) {
			append(&entries, Tg_Entry{
				id      = strings.clone(srv.id, context.temp_allocator),
				slug    = strings.clone(srv.slug, context.temp_allocator),
				name    = strings.clone(srv.name, context.temp_allocator),
				enabled = srv.enabled,
			})
		}
	}
	sync.mutex_unlock(&g_mcpx.mu)

	h := strings.trim_space(hint)
	if len(h) > 0 {
		for e in entries {
			if e.id == h || strings.equal_fold(e.slug, h) || strings.equal_fold(e.name, h) {
				if e.enabled && telegram_is_paired(dir, e.id) {
					return strings.clone(e.id, allocator), true, ""
				}
				return "", false, strings.clone("That Telegram account isn't signed in. Open Settings > MCP servers to pair.", allocator)
			}
		}
		return "", false, strings.clone("That Telegram account is no longer connected.", allocator)
	}

	paired := make([dynamic]string, 0, len(entries), context.temp_allocator)
	for e in entries {
		if e.enabled && telegram_is_paired(dir, e.id) {
			append(&paired, e.id)
		}
	}
	if len(paired) == 0 {
		return "", false, strings.clone("Telegram is not signed in. Open Settings > MCP servers to pair.", allocator)
	}
	if len(paired) == 1 {
		return strings.clone(paired[0], allocator), true, ""
	}
	return "", false, strings.clone("Multiple Telegram accounts are paired. Specify the Telegram server ID or name as source_name.", allocator)
}

// Inspect a raw JSON-RPC response from `diri-telegram` tools/call and detect both JSON-RPC errors
// and MCP tool-level `isError: true` failures.
telegram_mcp_reply_ok :: proc(resp: string, allocator := context.temp_allocator) -> (ok: bool, msg: string) {
	v, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, is_obj := v.(json.Object)
	if perr != .None || !is_obj {
		return false, strings.clone(len(resp) > 0 ? resp : "Invalid response from Telegram helper.", allocator)
	}
	if eo, has_err := ro["error"].(json.Object); has_err {
		return false, strings.clone(json_obj_str(eo, "message", "Telegram reply failed."), allocator)
	}
	res, has_res := ro["result"].(json.Object)
	if !has_res {
		return false, strings.clone("Invalid response from Telegram helper.", allocator)
	}
	txt := ""
	if arr, has_c := res["content"].(json.Array); has_c && len(arr) > 0 {
		if first, is_o := arr[0].(json.Object); is_o {
			txt = json_obj_str(first, "text")
		}
	}
	if json_obj_bool(res, "isError") {
		return false, strings.clone(len(txt) > 0 ? txt : "Telegram reply failed.", allocator)
	}
	return true, strings.clone(len(txt) > 0 ? txt : resp, allocator)
}

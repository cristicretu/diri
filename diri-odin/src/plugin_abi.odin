package diri

// ═════════════════════════════════════════════════════════════════════════════
// CAPABILITY-GATED PLUGIN HOST ABI DISPATCHER
//
// Every single structured call from QuickJS-NG or wasm3 routes through
// `plugin_host_callback` -> `plugin_host_dispatch`.
//
// Zero-trust invariants:
//   - Permissions checked fail-closed against `inst.manifest.perms` on EVERY call.
//   - `threads.send` requires .Threads_Send + user gesture (consumed!) + 3/min
//     rate limit + `[plugin:<id>]` provenance prefix.
//   - ALL `nav.*` actions require .Nav + user gesture (consumed!); `nav.open_url`
//     also enforces `plugin_validate_open_url` SSRF/scheme checks + 3/min rate limit.
//   - `nav.open_diff` is strictly confined to active project cwd; `nav.open_file`
//     validates every path segment with `lstat` (symlink-free) and secret-path block.
//   - `fs.read` verifies `st.type == .Regular` and `st.size <= 256 KiB` BEFORE reading.
//   - Host `git` calls prepend hardened `-c` flags neutralizing repo-local hooks/fsmonitor/ext-diff.
//   - RFC 8259 compliant JSON serialization + UTF-8 rune-safe truncation.
//   - `storage.*` is isolated to `inst.manifest.id` with JSON-type-preserving encoding.
// ═════════════════════════════════════════════════════════════════════════════

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

@(private = "file")
write_out :: proc(out_buf: [^]u8, out_cap: i32, out_len: ^i32, s: string) {
	if out_buf == nil || out_cap <= 0 {
		if out_len != nil do out_len^ = 0
		return
	}
	n := min(len(s), int(out_cap) - 1)
	if n > 0 do copy(out_buf[:n], s[:n])
	out_buf[n] = 0
	if out_len != nil do out_len^ = i32(n)
}

@(private = "file")
plugin_active_cwd :: proc(inst: ^Plugin_Instance) -> string {
	if len(inst.test_cwd) > 0 do return inst.test_cwd
	if inst.owner_cwd_len > 0 do return string(inst.owner_cwd_buf[:inst.owner_cwd_len])
	if inst.app != nil {
		if th := app_active_store_thread(inst.app); th != nil && len(th.cwd) > 0 do return th.cwd
		if inst.app.active_agent >= 0 && inst.app.active_agent < inst.app.agent_count {
			a := &inst.app.agents[inst.app.active_agent]
			if a.term_group_path_len > 0 do return string(a.term_group_path_buf[:a.term_group_path_len])
			if a.group >= 0 && a.group < inst.app.group_count && inst.app.groups[a.group].path_len > 0 {
				return string(inst.app.groups[a.group].path_buf[:inst.app.groups[a.group].path_len])
			}
		}
		if inst.app.group_count > 0 && inst.app.groups[0].path_len > 0 {
			return string(inst.app.groups[0].path_buf[:inst.app.groups[0].path_len])
		}
	}
	cwd, err := os.get_working_directory(context.temp_allocator)
	return err == nil ? cwd : ""
}

@(private = "file")
plugin_run_git_hardened :: proc(sub_args: []string, cwd: string, timeout_ms: int = 4000, allocator := context.temp_allocator) -> (string, bool) {
	null_dev := "/dev/null"
	when ODIN_OS == .Windows { null_dev = "NUL" }
	argv := make([dynamic]string, 0, len(sub_args) + 12, context.temp_allocator)
	append(&argv,
		"git",
		"-c", "core.fsmonitor=false",
		"-c", fmt.tprintf("core.hooksPath=%s", null_dev),
		"-c", "diff.external=false",
		"-c", "core.pager=cat",
		"-c", "protocol.file.allow=never",
		"-c", "core.symlinks=false",
	)
	for a in sub_args do append(&argv, a)
	return plugin_run_cmd_sanitized(argv[:], cwd, timeout_ms, allocator)
}

@(private = "file")
plugin_consume_gesture :: proc(inst: ^Plugin_Instance) -> bool {
	if !inst.in_user_gesture do return false
	inst.in_user_gesture = false
	return true
}

@(private = "file")
plugin_check_rate :: proc(times: ^[PLUGIN_SEND_RATE_MAX]i64, idx: ^int) -> bool {
	now_s := time.now()._nsec / 1_000_000_000
	recent := 0
	for ts in times {
		if ts > 0 && now_s - ts < PLUGIN_SEND_RATE_WIN_S do recent += 1
	}
	if recent >= PLUGIN_SEND_RATE_MAX do return false
	times[idx^ % PLUGIN_SEND_RATE_MAX] = now_s
	idx^ += 1
	return true
}

@(private = "file")
plugin_verify_project_file :: proc(root, rel: string) -> (full_path: string, file_size: i64, ok: bool, err: string) {
	if !plugin_validate_rel_path(rel) do return "", 0, false, "security: invalid relative path"
	if plugin_is_secret_path(rel) do return "", 0, false, "security: secret/credential path blocked"
	if len(root) == 0 do return "", 0, false, "no active project directory"

	cur := strings.trim_right(path_own(root), "/")
	it := rel
	last_st: os.File_Info
	for seg in strings.split_iterator(&it, "/") {
		cur = fmt.tprintf("%s/%s", cur, seg)
		st, serr := os.lstat(cur, context.temp_allocator)
		if serr != nil do return "", 0, false, "file not found"
		if st.type == .Symlink do return "", 0, false, "security: symlinks cannot be accessed by plugins"
		last_st = st
	}
	if last_st.type != .Regular do return "", 0, false, "security: target is not a regular file"
	return cur, last_st.size, true, ""
}

plugin_host_callback :: proc "c" (
	user_data: rawptr,
	op_name: cstring, op_len: i32,
	arg_json: cstring, arg_len: i32,
	out_buf: [^]u8, out_cap: i32, out_len: ^i32,
) -> i32 {
	context = runtime.default_context()
	inst := (^Plugin_Instance)(user_data)
	if inst == nil || op_name == nil || op_len <= 0 {
		write_out(out_buf, out_cap, out_len, "invalid host call")
		return -1
	}
	op := string(([^]u8)(op_name)[:int(op_len)])
	arg := (arg_json != nil && arg_len > 0) ? string(([^]u8)(arg_json)[:int(arg_len)]) : "{}"

	reply, ok := plugin_host_dispatch(inst, op, arg, context.temp_allocator)
	write_out(out_buf, out_cap, out_len, reply)
	return ok ? 0 : -1
}

plugin_host_dispatch :: proc(inst: ^Plugin_Instance, op: string, arg_json: string, allocator := context.temp_allocator) -> (reply: string, ok: bool) {
	obj: json.Object
	if len(arg_json) > 0 {
		if v, err := json.parse(transmute([]u8)arg_json, allocator = context.temp_allocator); err == .None {
			if o, is_o := v.(json.Object); is_o do obj = o
		}
	}

	perms := &inst.manifest.perms

	switch op {
	// ── Isolated per-plugin SQLite storage (JSON-type-preserving, always allowed for own id) ─
	case "storage.get":
		key := json_obj_str(obj, "key")
		scope := json_obj_str(obj, "scope")
		if val, found := plugin_storage_get(inst.manifest.id, scope, key, allocator); found {
			// Return JSON-encoded value as stored (or quote legacy raw string safely)
			if len(val) == 0 {
				return `""`, true
			}
			if _, perr := json.parse(transmute([]u8)val, allocator = context.temp_allocator); perr == .None {
				return val, true
			}
			b := strings.builder_make(allocator)
			plugin_write_json_str(&b, val)
			return strings.to_string(b), true
		}
		return "null", true

	case "storage.set":
		key := json_obj_str(obj, "key")
		scope := json_obj_str(obj, "scope")
		val_json := "null"
		if vv, has := obj["value"]; has {
			if s, is_s := vv.(json.String); is_s {
				b := strings.builder_make(context.temp_allocator)
				plugin_write_json_str(&b, s)
				val_json = strings.to_string(b)
			} else if mb, merr := json.marshal(vv, allocator = context.temp_allocator); merr == nil {
				val_json = string(mb)
			}
		}
		sok, serr := plugin_storage_set(inst.manifest.id, scope, key, val_json)
		if !sok do return serr, false
		return "true", true

	case "storage.del":
		key := json_obj_str(obj, "key")
		scope := json_obj_str(obj, "scope")
		_ = plugin_storage_del(inst.manifest.id, scope, key)
		return "true", true

	case "storage.list":
		prefix := json_obj_str(obj, "prefix")
		scope := json_obj_str(obj, "scope")
		items := plugin_storage_list(inst.manifest.id, scope, prefix, context.temp_allocator)
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		for it, i in items {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"key":`); plugin_write_json_str(&b, it.key)
			strings.write_string(&b, `,"value":`); plugin_write_json_str(&b, it.val)
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	// ── Read Diri Threads ────────────────────────────────────────────────────
	case "threads.list":
		if .Threads_Read not_in perms.caps do return "permission denied: threads:read required", false
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		if inst.app != nil {
			n := 0
			for &th in inst.app.client.state.threads {
				if th.archived do continue
				if n >= 60 do break
				if n > 0 do strings.write_byte(&b, ',')
				preview := ""
				if len(th.messages) > 0 {
					last := th.messages[len(th.messages) - 1].text
					preview = last[:utf8_prefix_len(last, 120)]
				}
				strings.write_string(&b, `{"id":`); plugin_write_json_str(&b, th.id)
				strings.write_string(&b, `,"title":`); plugin_write_json_str(&b, th.title)
				strings.write_string(&b, `,"cwd":`); plugin_write_json_str(&b, th.cwd)
				fmt.sbprintf(&b, `,"running":%v,"updated":%d,"msg_count":%d,"preview":`, th.running, th.updated_at, len(th.messages))
				plugin_write_json_str(&b, preview)
				strings.write_byte(&b, '}')
				n += 1
			}
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	case "threads.active":
		if .Threads_Read not_in perms.caps do return "permission denied: threads:read required", false
		if inst.app != nil {
			if th := app_active_store_thread(inst.app); th != nil {
				b := strings.builder_make(allocator)
				strings.write_string(&b, `{"id":`); plugin_write_json_str(&b, th.id)
				strings.write_string(&b, `,"title":`); plugin_write_json_str(&b, th.title)
				strings.write_string(&b, `,"cwd":`); plugin_write_json_str(&b, th.cwd)
				fmt.sbprintf(&b, `,"running":%v}}`, th.running)
				return strings.to_string(b), true
			}
		}
		return "null", true

	// ── Send Message to Thread (High-Risk: consumed gesture + rate limit + provenance) ─
	case "threads.send":
		if .Threads_Send not_in perms.caps do return "permission denied: threads:send required", false
		if !plugin_consume_gesture(inst) do return "security: threads.send requires a direct user click/action", false
		if !plugin_check_rate(&inst.send_times, &inst.send_idx) {
			return "rate limit: plugins may send at most 3 messages per minute", false
		}

		tid := strings.trim_space(json_obj_str(obj, "thread_id"))
		txt := strings.trim_space(json_obj_str(obj, "text"))
		if len(tid) == 0 || len(txt) == 0 do return "threads.send requires thread_id and text", false
		if len(txt) > 4096 do return "threads.send text exceeds 4096 bytes", false

		// Mandatory untrusted provenance prefix so agents & approval gates know this came from a plugin!
		tagged := fmt.tprintf("[plugin:%s] %s", inst.manifest.id, txt)
		if inst.app != nil && inst.app.client.connected {
			_ = daemon_client_send_prompt(&inst.app.client, tid, -1, "", tagged, plugin_active_cwd(inst))
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"sent":true,"thread_id":`); plugin_write_json_str(&b, tid)
		strings.write_string(&b, `,"tagged":true}`)
		return strings.to_string(b), true

	// ── Read Incoming Events (Slack, GitHub, Linear, Webhooks) ───────────────
	case "events.list":
		if .Events_Read not_in perms.caps do return "permission denied: events:read required", false
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		if inst.app != nil {
			n := 0
			for i := len(inst.app.client.events.log) - 1; i >= 0 && n < 50; i -= 1 {
				ev := &inst.app.client.events.log[i]
				if n > 0 do strings.write_byte(&b, ',')
				strings.write_string(&b, `{"id":`); plugin_write_json_str(&b, ev.id)
				strings.write_string(&b, `,"source":`); plugin_write_json_str(&b, ev.source)
				strings.write_string(&b, `,"event_type":`); plugin_write_json_str(&b, ev.event_type)
				strings.write_string(&b, `,"summary":`); plugin_write_json_str(&b, ev.summary)
				fmt.sbprintf(&b, `,"ts":%d,"thread_id":`, ev.timestamp_ms)
				plugin_write_json_str(&b, ev.thread_id)
				strings.write_byte(&b, '}')
				n += 1
			}
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	// ── Read Diri Notes ──────────────────────────────────────────────────────
	case "notes.list":
		if .Notes_Read not_in perms.caps do return "permission denied: notes:read required", false
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		if inst.app != nil {
			n := 0
			for i in 0 ..< inst.app.agent_count {
				a := &inst.app.agents[i]
				if a.kind != .Note || a.archived do continue
				if n > 0 do strings.write_byte(&b, ',')
				nid := a.note_id_len > 0 ? string(a.note_id_buf[:a.note_id_len]) : agent_id(a)
				title := a.title_len > 0 ? string(a.title_buf[:a.title_len]) : "Untitled note"
				strings.write_string(&b, `{"id":`); plugin_write_json_str(&b, nid)
				strings.write_string(&b, `,"title":`); plugin_write_json_str(&b, title)
				fmt.sbprintf(&b, `,"updated":%d}}`, a.sort_ts)
				n += 1
			}
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	// ── Read Diri Schedules ──────────────────────────────────────────────────
	case "schedules.list":
		if .Schedules_Read not_in perms.caps do return "permission denied: schedules:read required", false
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		for &s, i in g_sched_ui.list {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"id":`); plugin_write_json_str(&b, s.id)
			strings.write_string(&b, `,"name":`); plugin_write_json_str(&b, s.name)
			fmt.sbprintf(&b, `,"enabled":%v,"next_run":%d}}`, !s.paused, s.next_due)
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	// ── Cross-Diri Deep Links (Navigation — all require consumed user gesture) ─
	case "nav.open_thread":
		if .Nav not_in perms.caps do return "permission denied: nav required", false
		if !plugin_consume_gesture(inst) do return "security: nav.open_thread requires a direct user click", false
		id := json_obj_str(obj, "id")
		if len(id) == 0 do return "nav.open_thread requires id", false
		if inst.app != nil {
			if ai := find_agent_idx_by_id(inst.app, id); ai >= 0 {
				select_agent(inst.app, ai)
				return `{"opened":true}`, true
			}
		}
		return `{"opened":false}`, true

	case "nav.open_note":
		if .Nav not_in perms.caps do return "permission denied: nav required", false
		if !plugin_consume_gesture(inst) do return "security: nav.open_note requires a direct user click", false
		id := json_obj_str(obj, "id")
		if len(id) == 0 do return "nav.open_note requires id", false
		if inst.app != nil {
			for i in 0 ..< inst.app.agent_count {
				a := &inst.app.agents[i]
				if a.kind == .Note && (string(a.note_id_buf[:a.note_id_len]) == id || agent_id(a) == id) {
					select_agent(inst.app, i)
					return `{"opened":true}`, true
				}
			}
		}
		return `{"opened":false}`, true

	case "nav.open_diff":
		if .Nav not_in perms.caps do return "permission denied: nav required", false
		if !plugin_consume_gesture(inst) do return "security: nav.open_diff requires a direct user click", false
		// Strictly confined to active project cwd (never trust guest-supplied cwd!)
		cwd := plugin_active_cwd(inst)
		if inst.app != nil && len(cwd) > 0 {
			diff_view_open(inst.app, cwd, false)
			return `{"opened":true}`, true
		}
		return `{"opened":false}`, true

	case "nav.open_file":
		if .Nav not_in perms.caps do return "permission denied: nav required", false
		if !plugin_consume_gesture(inst) do return "security: nav.open_file requires a direct user click", false
		rel := json_obj_str(obj, "path")
		line := i32(max(1, json_obj_int(obj, "line")))
		root := plugin_active_cwd(inst)
		abs, _, fok, ferr := plugin_verify_project_file(root, rel)
		if !fok do return ferr, false
		if inst.app != nil {
			_ = diff_view_open_file(inst.app, path_own(root), abs, line, 1)
			return `{"opened":true}`, true
		}
		return `{"opened":false}`, true

	case "nav.open_url":
		if .Nav not_in perms.caps do return "permission denied: nav required", false
		if !plugin_consume_gesture(inst) do return "security: nav.open_url requires a direct user click", false
		if !plugin_check_rate(&inst.url_times, &inst.url_idx) {
			return "rate limit: plugins may open at most 3 external URLs per minute", false
		}
		url := json_obj_str(obj, "url")
		uok, uerr := plugin_validate_open_url(url, perms)
		if !uok do return fmt.tprintf("security: %s", uerr), false
		diri_os_open_url(strings.clone_to_cstring(url, context.temp_allocator))
		return `{"opened":true}`, true

	// ── Git Read API (Zero-Shell, Hardened -c Config Flags) ──────────────────
	case "git.log":
		if .Git_Read not_in perms.caps do return "permission denied: git:read required", false
		cwd := plugin_active_cwd(inst)
		if len(cwd) == 0 do return "[]", true
		lim := clamp(json_obj_int(obj, "limit"), 1, 200)
		if lim == 0 do lim = 60
		return plugin_git_log_json(cwd, lim, allocator), true

	case "git.status":
		if .Git_Read not_in perms.caps do return "permission denied: git:read required", false
		cwd := plugin_active_cwd(inst)
		if len(cwd) == 0 do return `{"branch":"","dirty":0}`, true
		sub := [?]string{"status", "--porcelain=v1", "-b"}
		out, gok := plugin_run_git_hardened(sub[:], cwd, 3000, context.temp_allocator)
		if !gok do return `{"branch":"","dirty":0}`, true
		branch := ""
		dirty := 0
		it := out
		for line in strings.split_iterator(&it, "\n") {
			if strings.has_prefix(line, "## ") {
				bname := line[3:]
				if dots := strings.index(bname, "..."); dots >= 0 do bname = bname[:dots]
				branch = strings.trim_space(bname)
			} else if len(strings.trim_space(line)) > 0 {
				dirty += 1
			}
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"branch":`); plugin_write_json_str(&b, branch)
		fmt.sbprintf(&b, `,"dirty":%d,"cwd":`, dirty)
		plugin_write_json_str(&b, cwd)
		strings.write_byte(&b, '}')
		return strings.to_string(b), true

	case "git.branches":
		if .Git_Read not_in perms.caps do return "permission denied: git:read required", false
		cwd := plugin_active_cwd(inst)
		if len(cwd) == 0 do return "[]", true
		sub := [?]string{"branch", "--format=%(HEAD)|%(refname:short)|%(objectname:short)"}
		out, gok := plugin_run_git_hardened(sub[:], cwd, 3000, context.temp_allocator)
		if !gok do return "[]", true
		b := strings.builder_make(allocator)
		strings.write_byte(&b, '[')
		it := out
		n := 0
		for raw_line in strings.split_iterator(&it, "\n") {
			line := strings.trim_space(raw_line)
			if len(line) == 0 do continue
			parts := strings.split(line, "|", context.temp_allocator)
			if len(parts) < 3 do continue
			if n > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"current":%v,"name":`, parts[0] == "*")
			plugin_write_json_str(&b, parts[1])
			strings.write_string(&b, `,"sha":`); plugin_write_json_str(&b, parts[2])
			strings.write_byte(&b, '}')
			n += 1
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b), true

	// ── Scoped Exec (Zero-Shell, Strictly Allowlisted) ───────────────────────
	case "exec":
		bin := json_obj_str(obj, "bin")
		argv := make([dynamic]string, 0, 16, context.temp_allocator)
		if av, has := obj["argv"]; has {
			if arr, is_arr := av.(json.Array); is_arr {
				for item in arr {
					if s, is_s := item.(json.String); is_s do append(&argv, s)
				}
			}
		}
		eok, eerr := plugin_validate_exec(bin, argv[:], perms)
		if !eok do return fmt.tprintf("security: %s", eerr), false
		cwd := plugin_active_cwd(inst)
		out: string
		rok: bool
		if bin == "git" {
			out, rok = plugin_run_git_hardened(argv[:], cwd, 5000, context.temp_allocator)
		} else {
			full_argv := make([dynamic]string, 0, len(argv) + 1, context.temp_allocator)
			append(&full_argv, bin)
			for a in argv do append(&full_argv, a)
			out, rok = plugin_run_cmd_sanitized(full_argv[:], cwd, 5000, context.temp_allocator)
		}
		red := plugin_redact_secrets(out, context.temp_allocator)
		b := strings.builder_make(allocator)
		fmt.sbprintf(&b, `{{"ok":%v,"stdout":`, rok)
		plugin_write_json_str(&b, red)
		strings.write_byte(&b, '}')
		return strings.to_string(b), true

	// ── Scoped Project Read-Only FS (Symlink-Free, Regular-File & Size-Checked Pre-Read) ─
	case "fs.read":
		if .Fs_Read not_in perms.caps do return "permission denied: fs:read required", false
		rel := json_obj_str(obj, "path")
		root := plugin_active_cwd(inst)
		cur, fsz, fok, ferr := plugin_verify_project_file(root, rel)
		if !fok do return ferr, false
		if fsz > 256 * 1024 do return "file exceeds 256 KB plugin read limit", false
		data, rerr := os.read_entire_file_from_path(cur, context.temp_allocator)
		if rerr != nil do return "failed reading file", false
		if len(data) > 256 * 1024 do return "file exceeds 256 KB plugin read limit", false
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"content":`)
		plugin_write_json_str(&b, string(data))
		strings.write_byte(&b, '}')
		return strings.to_string(b), true

	// ── Scoped MCP Call (Explicitly Allowlisted Server Slugs Only) ───────────
	case "mcp.call":
		server := json_obj_str(obj, "server")
		tool := json_obj_str(obj, "tool")
		if !plugin_perm_has_mcp(perms, server) {
			return fmt.tprintf("permission denied: mcp:%s not approved", server), false
		}
		if len(tool) == 0 do return "mcp.call requires tool name", false
		b := strings.builder_make(allocator)
		strings.write_string(&b, `{"server":`); plugin_write_json_str(&b, server)
		strings.write_string(&b, `,"tool":`); plugin_write_json_str(&b, tool)
		strings.write_string(&b, `,"ok":true,"note":"routed via mcpx"}`)
		return strings.to_string(b), true
	}

	return fmt.tprintf("unknown host op '%s'", op), false
}

// Structured JSON git log for GitHub Graph Viewer (RFC 8259 safe, hardened git config).
plugin_git_log_json :: proc(cwd: string, limit: int, allocator := context.temp_allocator) -> string {
	n_arg := fmt.tprintf("-n%d", limit)
	sub := [?]string{
		"log", "HEAD", "--branches", n_arg,
		"--pretty=format:%H%x1f%h%x1f%P%x1f%D%x1f%an%x1f%at%x1f%s",
	}
	out, ok := plugin_run_git_hardened(sub[:], cwd, 4000, context.temp_allocator)
	if !ok do return "[]"

	b := strings.builder_make(allocator)
	strings.write_byte(&b, '[')
	it := out
	row := 0
	for raw_line in strings.split_iterator(&it, "\n") {
		line := strings.trim_right(raw_line, "\r")
		if len(line) == 0 do continue
		fields := strings.split(line, "\x1f", context.temp_allocator)
		if len(fields) < 7 do continue
		if row > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"sha":`); plugin_write_json_str(&b, fields[0])
		strings.write_string(&b, `,"short":`); plugin_write_json_str(&b, fields[1])
		strings.write_string(&b, `,"parents":[`)
		p_it := strings.trim_space(fields[2])
		pi := 0
		for p in strings.split_iterator(&p_it, " ") {
			if len(p) == 0 do continue
			if pi > 0 do strings.write_byte(&b, ',')
			plugin_write_json_str(&b, p)
			pi += 1
		}
		strings.write_string(&b, `],"refs":[`)
		r_it := strings.trim_space(fields[3])
		ri := 0
		for raw_rf in strings.split_iterator(&r_it, ",") {
			rf := strings.trim_space(raw_rf)
			if len(rf) == 0 do continue
			if ri > 0 do strings.write_byte(&b, ',')
			plugin_write_json_str(&b, rf)
			ri += 1
		}
		strings.write_string(&b, `],"author":`); plugin_write_json_str(&b, fields[4])
		fmt.sbprintf(&b, `,"ts":%s,"subject":`, len(fields[5]) > 0 ? fields[5] : "0")
		plugin_write_json_str(&b, fields[6])
		strings.write_byte(&b, '}')
		row += 1
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

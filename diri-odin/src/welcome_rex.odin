package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "../sysport/posix"

// Read-only discovery of local Rex sessions and terminal blocks via the `rex` CLI.
// Never reads Rex's private state files, never starts a Rex server (`--autostart=false`),
// and never persists or logs raw resume commands or environment variables.

WL_REX_MAX_SESSIONS :: 64
WL_REX_MAX_BLOCKS :: 256
WL_REX_MAX_OUTPUT_BYTES :: 8 << 20
WL_REX_SCAN_BUDGET :: 10 * time.Second
WL_REX_CREATOR_TERMINAL :: "com.superlogical.terminal"

Wl_Rex_Pane :: struct {
	server_id:     string, // stable server identity (host_id or primary listener endpoint)
	block_id:      string, // full Rex block ID (e.g. "block:01a1...")
	session_id:    string,
	session_label: string,
	window_label:  string,
	block_label:   string,
	cwd:           string,
	project_path:  string,
	agent:         string, // canonical agent name ("claude", "codex", ...) or "" for shell
	resume_id:     string, // validated conversation id from a chosen + trusted resume record
}

Wl_Rex_Runner :: proc(args: []string, user_data: rawptr, allocator: runtime.Allocator) -> (stdout: []byte, ok: bool)

@(private = "file")
Wl_Rex_Exec_Ctx :: struct {
	bin: string,
	env: []string,
}

@(private = "file")
Wl_Rex_Session_Ref :: struct {
	id:    string,
	label: string,
}

@(private = "file")
Wl_Rex_Block_Ref :: struct {
	session_id:    string,
	session_label: string,
	window_label:  string,
	block_id:      string,
	block_label:   string,
	host_id:       string,
}

@(private = "file")
wl_rex_is_exec :: proc(path: string) -> bool {
	if len(path) == 0 || !os.is_file(path) do return false
	when ODIN_OS == .Windows {
		return true
	} else {
		return posix.access(strings.clone_to_cstring(path, context.temp_allocator), {.X_OK}) == .OK
	}
}

// Finds the `rex` CLI binary without requiring it to be on the GUI app's minimal PATH.
// `<home>/.local/bin/rex` is checked first so user-local installs and test fixtures win cleanly.
wl_rex_find_bin :: proc(home: string, allocator := context.temp_allocator) -> string {
	h := strings.trim_right(home, "/\\")
	exe_name := "rex.exe" when ODIN_OS == .Windows else "rex"
	if len(h) > 0 {
		local_cand := fmt.tprintf("%s/.local/bin/%s", h, exe_name)
		if wl_rex_is_exec(local_cand) do return strings.clone(local_cand, allocator)
	}
	if rbd, ok := os.lookup_env("REX_BIN_DIR", context.temp_allocator); ok && len(rbd) > 0 {
		cand := fmt.tprintf("%s/%s", strings.trim_right(rbd, "/\\"), exe_name)
		if wl_rex_is_exec(cand) do return strings.clone(cand, allocator)
	}
	path_sep := ";" when ODIN_OS == .Windows else ":"
	if path_env, ok := os.lookup_env("PATH", context.temp_allocator); ok && len(path_env) > 0 {
		rest := path_env
		for dir in strings.split_iterator(&rest, path_sep) {
			if len(dir) == 0 do continue
			cand := fmt.tprintf("%s/%s", strings.trim_right(dir, "/\\"), exe_name)
			if wl_rex_is_exec(cand) do return strings.clone(cand, allocator)
		}
	}
	when ODIN_OS == .Darwin {
		cands := [4]string{
			"/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex",
			len(h) > 0 ? fmt.tprintf("%s/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex", h) : "",
			"/opt/homebrew/bin/rex",
			"/usr/local/bin/rex",
		}
		for c in cands {
			if wl_rex_is_exec(c) do return strings.clone(c, allocator)
		}
	} else when ODIN_OS == .Windows {
		cands := [2]string{
			len(h) > 0 ? fmt.tprintf("%s/AppData/Local/Programs/Rex/rex.exe", h) : "",
			"C:/Program Files/Rex/rex.exe",
		}
		for c in cands {
			if wl_rex_is_exec(c) do return strings.clone(c, allocator)
		}
	} else {
		cands := [2]string{
			"/usr/local/bin/rex",
			"/usr/bin/rex",
		}
		for c in cands {
			if wl_rex_is_exec(c) do return strings.clone(c, allocator)
		}
	}
	return ""
}

// Child environment for `rex`: scopes HOME to `home` and strips Rex target overrides so the
// importer always talks to the local default server for `home`.
@(private = "file")
wl_rex_child_env :: proc(home: string, allocator := context.temp_allocator) -> []string {
	h := strings.trim_right(home, "/\\")
	base, _ := os.environ(allocator)
	env := make([dynamic]string, 0, len(base) + 2, allocator)
	for entry in base {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 do continue
		k := entry[:eq]
		v := entry[eq + 1:]
		switch k {
		case "HOME", "REX_SERVER", "REX_SESSION", "REX_WINDOW", "REX_BLOCK", "REX_CLIENT":
			continue
		case "USERPROFILE":
			when ODIN_OS == .Windows do continue
		case "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CONFIG_HOME":
			if len(h) > 0 && !strings.has_prefix(v, h) do continue
		}
		append(&env, entry)
	}
	if len(h) > 0 {
		append(&env, fmt.aprintf("HOME=%s", h, allocator = allocator))
		when ODIN_OS == .Windows {
			append(&env, fmt.aprintf("USERPROFILE=%s", h, allocator = allocator))
		}
	}
	return env[:]
}

@(private = "file")
wl_rex_exec_runner :: proc(args: []string, user_data: rawptr, allocator: runtime.Allocator) -> (stdout: []byte, ok: bool) {
	ctx := (^Wl_Rex_Exec_Ctx)(user_data)
	if ctx == nil || len(ctx.bin) == 0 do return nil, false
	cmd := make([dynamic]string, 0, len(args) + 4, context.temp_allocator)
	append(&cmd, ctx.bin, "--autostart=false", "--timeout", "2s")
	append(&cmd, ..args)
	st, out, _, err := proc_exec(os.Process_Desc{command = cmd[:], env = ctx.env}, allocator)
	if err != nil || !st.exited || st.exit_code != 0 || len(out) == 0 || len(out) > WL_REX_MAX_OUTPUT_BYTES {
		return nil, false
	}
	return out, true
}

wl_scan_rex :: proc(p: ^Wl_Plan, home: string) {
	bin := wl_rex_find_bin(home, context.temp_allocator)
	if len(bin) == 0 do return
	ctx := Wl_Rex_Exec_Ctx{
		bin = bin,
		env = wl_rex_child_env(home, context.temp_allocator),
	}
	wl_scan_rex_with_runner(p, home, wl_rex_exec_runner, &ctx)
}

wl_scan_rex_with_runner :: proc(p: ^Wl_Plan, home: string, run: Wl_Rex_Runner, user_data: rawptr) {
	if p == nil || run == nil do return
	h := strings.trim_right(home, "/\\")
	t0 := time.tick_now()

	// 1. Discover sessions (cheap, read-only, fails fast when no local Rex server is running).
	ls_out, ls_ok := run({"ls", "--json"}, user_data, context.temp_allocator)
	if !ls_ok || len(ls_out) == 0 do return

	sessions := make([dynamic]Wl_Rex_Session_Ref, 0, 8, context.temp_allocator)
	wl_rex_parse_ls(ls_out, &sessions)
	if len(sessions) == 0 do return

	// 2. Fetch server identity and local host_id (optional: degrades cleanly on partial data).
	server_id, local_host_id := "", ""
	if st_out, st_ok := run({"api", "call", "server.status"}, user_data, context.temp_allocator); st_ok && len(st_out) > 0 {
		server_id, local_host_id = wl_rex_parse_server_status(st_out)
	}

	local_hostname := wl_rex_local_hostname()
	seen_blocks := make(map[string]bool, 32, context.temp_allocator)
	block_count := 0

	// 3. Inspect each session and its local terminal blocks.
	for sess in sessions {
		if time.tick_since(t0) > WL_REX_SCAN_BUDGET || block_count >= WL_REX_MAX_BLOCKS do break
		if len(sess.id) == 0 || !wl_rex_is_safe_id(sess.id) do continue
		insp_out, insp_ok := run({"session", "inspect", sess.id, "--json"}, user_data, context.temp_allocator)
		if !insp_ok || len(insp_out) == 0 do continue

		blocks := make([dynamic]Wl_Rex_Block_Ref, 0, 8, context.temp_allocator)
		wl_rex_parse_session_inspect(insp_out, sess, local_host_id, &blocks)
		if len(blocks) == 0 do continue

		before_panes := len(p.rex)
		for blk in blocks {
			if time.tick_since(t0) > WL_REX_SCAN_BUDGET || block_count >= WL_REX_MAX_BLOCKS do break
			if blk.block_id in seen_blocks do continue
			seen_blocks[blk.block_id] = true
			block_count += 1

			// Query block metadata independently so partial failures degrade cleanly.
			proc_agent, proc_cwd, proc_home := "", "", ""
			if out, ok := run({"block", "call", "-b", blk.block_id, "process"}, user_data, context.temp_allocator); ok && len(out) > 0 {
				proc_agent, proc_cwd, proc_home = wl_rex_parse_process(out)
			}

			pwd_raw := ""
			if out, ok := run({"block", "call", "-b", blk.block_id, "pwd"}, user_data, context.temp_allocator); ok && len(out) > 0 {
				pwd_raw = wl_rex_parse_pwd(out)
			}

			res_agent, res_id, res_cwd := "", "", ""
			if out, ok := run({"block", "call", "-b", blk.block_id, "program_resume_records"}, user_data, context.temp_allocator); ok && len(out) > 0 {
				res_agent, res_id, res_cwd = wl_rex_parse_resume_records(out)
			}

			// Resolve local working directory: foreground process cwd > reported pwd > resume cwd.
			// If reported pwd explicitly points at a different host (file://remote/...), skip unless
			// a local path was reported directly by the local foreground process.
			cwd := ""
			pwd_remote := false
			if len(proc_cwd) > 0 {
				if norm, ok, _ := wl_rex_normalize_local_path(proc_cwd, proc_home, h, local_hostname); ok {
					cwd = norm
				}
			}
			if len(cwd) == 0 && len(pwd_raw) > 0 {
				if norm, ok, is_rem := wl_rex_normalize_local_path(pwd_raw, proc_home, h, local_hostname); ok {
					cwd = norm
				} else if is_rem {
					pwd_remote = true
				}
			}
			if len(cwd) == 0 && !pwd_remote && len(res_cwd) > 0 {
				if norm, ok, _ := wl_rex_normalize_local_path(res_cwd, proc_home, h, local_hostname); ok {
					cwd = norm
				}
			}
			if len(cwd) == 0 && !pwd_remote && len(proc_home) > 0 {
				if norm, ok, _ := wl_rex_normalize_local_path(proc_home, proc_home, h, local_hostname); ok {
					cwd = norm
				}
			}
			if len(cwd) == 0 || !path_abs(cwd) do continue

			// Prefer the chosen + trusted resume record's agent (matches resume_id);
			// otherwise use foreground/ancestor process detection.
			agent := res_agent
			resume_id := res_id
			if len(agent) == 0 {
				agent = proc_agent
				resume_id = ""
			}

			eff_server := server_id
			if len(eff_server) == 0 do eff_server = blk.host_id
			if len(eff_server) == 0 do eff_server = "local"

			proj_path := wl_rex_project_root(cwd, h)
			append(&p.rex, Wl_Rex_Pane{
				server_id     = strings.clone(eff_server),
				block_id      = strings.clone(blk.block_id),
				session_id    = strings.clone(blk.session_id),
				session_label = strings.clone(blk.session_label),
				window_label  = strings.clone(blk.window_label),
				block_label   = strings.clone(blk.block_label),
				cwd           = strings.clone(cwd),
				project_path  = strings.clone(proj_path),
				agent         = strings.clone(agent),
				resume_id     = strings.clone(resume_id),
			})
		}
		if len(p.rex) > before_panes do p.rex_sessions += 1
	}
}

// ── JSON Parsers ─────────────────────────────────────────────────────────────

@(private = "file")
wl_rex_is_safe_id :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 || s[0] == '-' do return false
	for b in transmute([]u8)s {
		if b <= 0x20 || b >= 0x7f do return false
	}
	return true
}

wl_rex_parse_server_status :: proc(data: []byte) -> (server_id: string, local_host_id: string) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, ok := v.(json.Object)
	if !ok do return
	host_id := strings.trim_space(json_obj_str(root, "host_id", ""))
	if len(host_id) > 0 {
		local_host_id = host_id
		server_id = host_id
		return
	}
	// Fallback when server has no state directory: use the primary listener endpoint.
	if listeners, lok := root["listeners"].(json.Array); lok {
		fallback := ""
		for lv in listeners {
			lo, is_o := lv.(json.Object)
			if !is_o do continue
			ep := strings.trim_space(json_obj_str(lo, "endpoint", ""))
			if len(ep) == 0 do continue
			if json_obj_bool(lo, "primary", false) {
				server_id = ep
				return
			}
			if len(fallback) == 0 do fallback = ep
		}
		if len(fallback) > 0 do server_id = fallback
	}
	return
}

@(private = "file")
wl_rex_parse_ls :: proc(data: []byte, out: ^[dynamic]Wl_Rex_Session_Ref) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, ok := v.(json.Object)
	if !ok do return
	arr, aok := root["sessions"].(json.Array)
	if !aok do return
	for sv in arr {
		if len(out^) >= WL_REX_MAX_SESSIONS do break
		so, sok := sv.(json.Object)
		if !sok do continue
		sid := strings.trim_space(json_obj_str(so, "session_id", ""))
		if !wl_rex_is_safe_id(sid) do continue
		append(out, Wl_Rex_Session_Ref{
			id    = sid,
			label = strings.trim_space(json_obj_str(so, "label", "")),
		})
	}
}

@(private = "file")
wl_rex_is_terminal_block :: proc(blk: json.Object) -> bool {
	creator := strings.trim_space(json_obj_str(blk, "creator_name", ""))
	if len(creator) > 0 {
		return creator == WL_REX_CREATOR_TERMINAL
	}
	flavor := strings.trim_space(json_obj_str(blk, "flavor", ""))
	return strings.has_prefix(flavor, WL_REX_CREATOR_TERMINAL + ".") || flavor == WL_REX_CREATOR_TERMINAL
}

@(private = "file")
wl_rex_parse_session_inspect :: proc(data: []byte, fallback_sess: Wl_Rex_Session_Ref, local_host_id: string, out: ^[dynamic]Wl_Rex_Block_Ref) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, ok := v.(json.Object)
	if !ok do return

	sid := strings.trim_space(json_obj_str(root, "session_id", ""))
	if len(sid) == 0 do sid = fallback_sess.id
	slabel := strings.trim_space(json_obj_str(root, "label", ""))
	if len(slabel) == 0 do slabel = fallback_sess.label

	wins, wok := root["windows"].(json.Array)
	if !wok do return
	for wv in wins {
		wo, is_w := wv.(json.Object)
		if !is_w do continue
		wlabel := strings.trim_space(json_obj_str(wo, "label", ""))
		layers, lok := wo["layers"].(json.Array)
		if !lok do continue
		for lv in layers {
			lo, is_l := lv.(json.Object)
			if !is_l do continue
			blocks, bok := lo["blocks"].(json.Array)
			if !bok do continue
			for bv in blocks {
				bo, is_b := bv.(json.Object)
				if !is_b do continue
				bid := strings.trim_space(json_obj_str(bo, "block_id", ""))
				if !wl_rex_is_safe_id(bid) do continue
				if !wl_rex_is_terminal_block(bo) do continue
				bhost := strings.trim_space(json_obj_str(bo, "host_id", ""))
				// Rex's contract: if block host_id != local server's host_id, the block is remote.
				if len(local_host_id) > 0 && len(bhost) > 0 && bhost != local_host_id do continue
				append(out, Wl_Rex_Block_Ref{
					session_id    = sid,
					session_label = slabel,
					window_label  = wlabel,
					block_id      = bid,
					block_label   = strings.trim_space(json_obj_str(bo, "label", "")),
					host_id       = bhost,
				})
			}
		}
	}
}

wl_rex_parse_pwd :: proc(data: []byte) -> string {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return ""
	root, ok := v.(json.Object)
	if !ok do return ""
	return strings.trim_space(json_obj_str(root, "pwd", ""))
}

// Extracts coding agent (if any), best cwd, and inherited home from `block call process`.
wl_rex_parse_process :: proc(data: []byte) -> (agent: string, cwd: string, proc_home: string) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, ok := v.(json.Object)
	if !ok do return

	proc_home = strings.trim_space(json_obj_str(root, "home", ""))

	if fg, fg_ok := root["foreground"].(json.Object); fg_ok {
		if a := wl_rex_agent_from_proc_entry(fg); len(a) > 0 do agent = a
		if c := strings.trim_space(json_obj_str(fg, "cwd", "")); len(c) > 0 do cwd = c
	}
	if ancs, aok := root["ancestors"].(json.Array); aok {
		for av in ancs {
			ao, is_o := av.(json.Object)
			if !is_o do continue
			if len(agent) == 0 {
				if a := wl_rex_agent_from_proc_entry(ao); len(a) > 0 do agent = a
			}
			if len(cwd) == 0 {
				if c := strings.trim_space(json_obj_str(ao, "cwd", "")); len(c) > 0 do cwd = c
			}
		}
	}
	if ch, ch_ok := root["child"].(json.Object); ch_ok {
		if len(agent) == 0 {
			if a := wl_rex_agent_from_proc_entry(ch); len(a) > 0 do agent = a
		}
		if len(cwd) == 0 {
			if c := strings.trim_space(json_obj_str(ch, "cwd", "")); len(c) > 0 do cwd = c
		}
	}
	return
}

@(private = "file")
wl_rex_path_base :: proc(p: string) -> string {
	s := strings.trim_right(strings.trim_space(p), "/\\")
	i := strings.last_index_any(s, "/\\")
	return i >= 0 ? s[i + 1:] : s
}

// Maps an executable token or rule name to a canonical coding agent name (never Shell/Generic).
wl_rex_agent_from_token :: proc(raw: string) -> string {
	tok := strings.trim_space(raw)
	tok = strings.trim_left(tok, "-") // login shells show "-zsh"
	if len(tok) == 0 do return ""
	tok = wl_rex_path_base(tok)
	low := strings.to_lower(tok, context.temp_allocator)
	for ext in ([4]string{".exe", ".cmd", ".bat", ".sh"}) {
		low = strings.trim_suffix(low, ext)
	}
	kind, ok := diri1_map_agent_kind(low)
	if !ok || kind == .Shell || kind == .Generic do return ""
	return wl_rex_agent_canonical_name(kind)
}

@(private = "file")
wl_rex_agent_canonical_name :: proc(kind: Tui_Agent_Kind) -> string {
	switch kind {
	case .Claude:      return "claude"
	case .Codex:       return "codex"
	case .Pi:          return "pi"
	case .Gemini:      return "gemini"
	case .Antigravity: return "antigravity"
	case .OpenCode:    return "opencode"
	case .Cursor:      return "cursor"
	case .Amp:         return "amp"
	case .Aider:       return "aider"
	case .Cline:       return "cline"
	case .Copilot:     return "copilot"
	case .Devin:       return "devin"
	case .Droid:       return "droid"
	case .Grok:        return "grok"
	case .Hermes:      return "hermes"
	case .Kilo:        return "kilo"
	case .Kimi:        return "kimi"
	case .Kiro:        return "kiro"
	case .Maki:        return "maki"
	case .Qoder:       return "qoder"
	case .Shell, .Generic:
		return ""
	}
	return ""
}

@(private = "file")
wl_rex_agent_from_path_hint :: proc(path: string) -> string {
	if len(path) == 0 do return ""
	if a := wl_rex_agent_from_token(path); len(a) > 0 do return a
	low := strings.to_lower(strings.trim_space(path), context.temp_allocator)
	switch {
	case strings.contains(low, "@anthropic-ai/claude-code"),
	     strings.contains(low, "/claude-code/"),
	     strings.contains(low, "/share/claude/versions/"):
		return "claude"
	case strings.contains(low, "@openai/codex"),
	     strings.contains(low, "/codex/"):
		return "codex"
	case strings.contains(low, "@google/gemini-cli"),
	     strings.contains(low, "/gemini-cli/"):
		return "gemini"
	case strings.contains(low, "pi-coding-agent"),
	     strings.contains(low, "/pi-agent/"):
		return "pi"
	case strings.contains(low, "/opencode/"):
		return "opencode"
	case strings.contains(low, "@github/copilot"),
	     strings.contains(low, "/copilot-cli/"):
		return "copilot"
	case strings.contains(low, "/aider/"):
		return "aider"
	case strings.contains(low, "/cursor-agent/"):
		return "cursor"
	}
	return ""
}

@(private = "file")
wl_rex_agent_from_proc_entry :: proc(p: json.Object) -> string {
	// invoked_path keeps the symlink name (e.g. ~/.local/bin/claude -> .../versions/2.1.352).
	if a := wl_rex_agent_from_token(json_obj_str(p, "invoked_path", "")); len(a) > 0 do return a
	if a := wl_rex_agent_from_token(json_obj_str(p, "argv0", "")); len(a) > 0 do return a
	if a := wl_rex_agent_from_token(json_obj_str(p, "name", "")); len(a) > 0 do return a
	if a := wl_rex_agent_from_path_hint(json_obj_str(p, "script", "")); len(a) > 0 do return a
	if a := wl_rex_agent_from_path_hint(json_obj_str(p, "path", "")); len(a) > 0 do return a
	return ""
}

// Parses `block call program_resume_records`.
// Only extracts an agent + validated resume ID from a record marked both `chosen` and `trusted`.
// Raw `command`, `reported_command`, and `env` are inspected transiently and never persisted.
wl_rex_parse_resume_records :: proc(data: []byte) -> (agent: string, resume_id: string, cwd: string) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, ok := v.(json.Object)
	if !ok do return
	records, rok := root["records"].(json.Array)
	if !rok do return

	for rv in records {
		rec, is_o := rv.(json.Object)
		if !is_o do continue
		if !json_obj_bool(rec, "chosen", false) || !json_obj_bool(rec, "trusted", false) do continue

		ag := wl_rex_agent_from_token(json_obj_str(rec, "rule", ""))
		if len(ag) == 0 do ag = wl_rex_agent_from_token(json_obj_str(rec, "program", ""))
		if len(ag) == 0 do ag = wl_rex_agent_from_path_hint(json_obj_str(rec, "program_path", ""))
		cmd_arr, has_cmd := rec["command"].(json.Array)
		if len(ag) == 0 && has_cmd && len(cmd_arr) > 0 {
			if c0, is_s := cmd_arr[0].(json.String); is_s {
				ag = wl_rex_agent_from_path_hint(c0)
			}
		}
		if len(ag) == 0 {
			if ow, o_ok := rec["owner"].(json.Object); o_ok {
				ag = wl_rex_agent_from_token(json_obj_str(ow, "name", ""))
			}
		}

		cwd = strings.trim_space(json_obj_str(rec, "cwd", ""))
		if len(ag) == 0 do return "", "", cwd

		kind, kok := diri1_map_agent_kind(ag)
		if !kok || kind == .Shell || kind == .Generic do return "", "", cwd

		rid := has_cmd ? wl_rex_extract_resume_id(kind, cmd_arr) : ""
		return ag, rid, cwd
	}
	return
}

@(private = "file")
wl_rex_flag_value :: proc(cmd: json.Array, flags: []string) -> string {
	for i := 1; i < len(cmd); i += 1 {
		arg, ok := cmd[i].(json.String)
		if !ok do continue
		if arg == "--" do break
		for f in flags {
			if arg == f {
				if i + 1 < len(cmd) {
					if val, vok := cmd[i + 1].(json.String); vok do return strings.trim_space(val)
				}
				return ""
			}
			prefix := strings.concatenate({f, "="}, context.temp_allocator)
			if strings.has_prefix(arg, prefix) {
				return strings.trim_space(arg[len(prefix):])
			}
		}
	}
	return ""
}

// Extracts and validates an agent-specific resume ID from a trusted Rex resume command array.
wl_rex_extract_resume_id :: proc(kind: Tui_Agent_Kind, cmd: json.Array) -> string {
	if len(cmd) < 2 do return ""
	raw := ""
	switch kind {
	case .Claude, .Gemini, .Cursor, .Droid, .Hermes, .Qoder:
		raw = wl_rex_flag_value(cmd, {"--resume", "-r"})
	case .Codex:
		// Codex built-in Rex rule: `codex resume <uuid>` (skip any leading options).
		for i := 1; i < len(cmd); i += 1 {
			arg, ok := cmd[i].(json.String)
			if !ok do continue
			if arg == "resume" {
				if i + 1 < len(cmd) {
					if val, vok := cmd[i + 1].(json.String); vok {
						raw = strings.trim_space(val)
					}
				}
				break
			}
		}
		if len(raw) == 0 {
			raw = wl_rex_flag_value(cmd, {"--resume"})
		}
	case .Pi, .Kimi:
		raw = wl_rex_flag_value(cmd, {"--session"})
	case .OpenCode, .Kilo:
		raw = wl_rex_flag_value(cmd, {"--session", "-s"})
	case .Copilot:
		raw = wl_rex_flag_value(cmd, {"--resume"})
	case .Antigravity:
		raw = wl_rex_flag_value(cmd, {"--conversation"})
	case .Amp, .Aider, .Cline, .Devin, .Grok, .Kiro, .Maki, .Shell, .Generic:
		return ""
	}
	if len(raw) == 0 do return ""
	allow_path := kind == .Pi
	if !diri1_is_safe_resume_id(raw, allow_path) do return ""
	if allow_path && strings.contains_rune(raw, '/') && !path_abs(raw) do return ""
	return raw
}

// ── Path Normalization & Project Root ────────────────────────────────────────

@(private = "file")
wl_rex_local_hostname :: proc() -> string {
	buf: [256]u8
	n := int(diri_os_device_name(raw_data(buf[:]), i32(len(buf))))
	if n <= 0 do return ""
	return strings.to_lower(strings.trim_suffix(string(buf[:n]), ".local"), context.temp_allocator)
}

@(private = "file")
wl_rex_hex_val :: proc(b: u8) -> (u8, bool) {
	switch b {
	case '0' ..= '9': return b - '0', true
	case 'a' ..= 'f': return b - 'a' + 10, true
	case 'A' ..= 'F': return b - 'A' + 10, true
	}
	return 0, false
}

@(private = "file")
wl_rex_pct_decode :: proc(s: string) -> (string, bool) {
	sb := strings.builder_make(0, len(s), context.temp_allocator)
	for i := 0; i < len(s); {
		b := s[i]
		if b == '%' {
			if i + 2 >= len(s) do return "", false
			hi, ok1 := wl_rex_hex_val(s[i + 1])
			lo, ok2 := wl_rex_hex_val(s[i + 2])
			if !ok1 || !ok2 do return "", false
			dec := (hi << 4) | lo
			if dec < 0x20 || dec == 0x7f do return "", false // reject NUL/control bytes
			strings.write_byte(&sb, dec)
			i += 3
		} else {
			if b < 0x20 || b == 0x7f do return "", false
			strings.write_byte(&sb, b)
			i += 1
		}
	}
	return strings.to_string(sb), true
}

// Normalizes a plain path or OSC 7 `file://` URL to a local absolute path.
// Sets `is_remote = true` when a `file://HOST/...` URL explicitly names a non-local host.
wl_rex_normalize_local_path :: proc(raw, proc_home, home, local_host: string) -> (path: string, ok: bool, is_remote: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 || strings.contains_any(s, "\x00\r\n") do return "", false, false

	if strings.has_prefix(s, "file://") || strings.has_prefix(s, "FILE://") {
		rest := s[7:]
		slash := strings.index_byte(rest, '/')
		if slash < 0 do return "", false, false
		host := strings.to_lower(rest[:slash], context.temp_allocator)
		host_base := strings.trim_suffix(host, ".local")
		is_local := len(host) == 0 || host == "localhost" || host == "127.0.0.1" || (len(local_host) > 0 && host_base == local_host)
		if !is_local do return "", false, true
		decoded, dok := wl_rex_pct_decode(rest[slash:])
		if !dok || len(decoded) == 0 do return "", false, false
		when ODIN_OS == .Windows {
			// file:///C:/Users/... -> C:/Users/...
			if len(decoded) >= 3 && decoded[0] == '/' && ((decoded[1] >= 'A' && decoded[1] <= 'Z') || (decoded[1] >= 'a' && decoded[1] <= 'z')) && decoded[2] == ':' {
				decoded = decoded[1:]
			}
		}
		s = decoded
	} else if s == "~" || strings.has_prefix(s, "~/") {
		base := len(proc_home) > 0 && path_abs(proc_home) ? strings.trim_right(proc_home, "/\\") : strings.trim_right(home, "/\\")
		if len(base) == 0 do return "", false, false
		s = len(s) == 1 ? base : fmt.tprintf("%s%s", base, s[1:])
	}

	if !path_abs(s) do return "", false, false
	if len(s) > 1 do s = strings.trim_right(s, "/")
	return s, true, false
}

// Walks up from `cwd` to find an enclosing git repository root for sidebar grouping.
// Skips TCC-protected folders so passive scans never trigger macOS privacy prompts.
@(private = "file")
wl_rex_project_root :: proc(cwd, home: string) -> string {
	clean := len(cwd) > 1 ? strings.trim_right(cwd, "/") : cwd
	if len(clean) == 0 || path_is_tcc_protected(clean, home) do return clean
	h := strings.trim_right(home, "/")
	cur := clean
	for _ in 0 ..< 6 {
		if len(cur) == 0 || cur == "/" || (len(h) > 0 && cur == h) do break
		if path_is_tcc_protected(cur, h) do break
		if os.exists(fmt.tprintf("%s/.git", cur)) do return cur
		slash := strings.last_index_byte(cur, '/')
		if slash <= 0 do break
		cur = cur[:slash]
	}
	return clean
}

// ── Labels, Deduplication & Migration Scan Conversion ────────────────────────

@(private = "file")
wl_rex_is_hex_suffix :: proc(s: string) -> bool {
	if len(s) < 4 || len(s) > 16 do return false
	for b in transmute([]u8)s {
		_, ok := wl_rex_hex_val(b)
		if !ok do return false
	}
	return true
}

@(private = "file")
wl_rex_is_default_window_label :: proc(s: string) -> bool {
	t := strings.trim_space(s)
	if len(t) == 0 do return true
	low := strings.to_lower(t, context.temp_allocator)
	if low == "window" do return true
	if strings.has_prefix(low, "window ") && wl_rex_is_hex_suffix(low[7:]) do return true
	return false
}

@(private = "file")
wl_rex_is_default_session_label :: proc(s: string) -> bool {
	t := strings.trim_space(s)
	if len(t) == 0 do return true
	low := strings.to_lower(t, context.temp_allocator)
	if low == "session" do return true
	if strings.has_prefix(low, "session ") && wl_rex_is_hex_suffix(low[8:]) do return true
	return false
}

@(private = "file")
wl_rex_is_default_block_label :: proc(s: string) -> bool {
	t := strings.trim_space(s)
	if len(t) == 0 do return true
	low := strings.to_lower(t, context.temp_allocator)
	return low == "shell" || low == "terminal"
}

@(private = "file")
wl_rex_eq_fold :: proc(a, b: string) -> bool {
	return strings.equal_fold(strings.trim_space(a), strings.trim_space(b))
}

// Builds a concise sidebar title preserving custom session/window/block labels without
// repeating the project name or Rex's auto-generated "Window <hex>" / "shell" placeholders.
wl_rex_pane_title :: proc(r: ^Wl_Rex_Pane, kind: Tui_Agent_Kind) -> string {
	proj_base := wl_rex_path_base(len(r.project_path) > 0 ? r.project_path : r.cwd)

	parts: [3]string
	n := 0
	push :: proc(parts: ^[3]string, n: ^int, val: string) {
		v := strings.trim_space(val)
		if len(v) == 0 || n^ >= 3 do return
		for i in 0 ..< n^ {
			if wl_rex_eq_fold(parts[i], v) do return
		}
		parts[n^] = v
		n^ += 1
	}

	if !wl_rex_is_default_session_label(r.session_label) && !wl_rex_eq_fold(r.session_label, proj_base) {
		push(&parts, &n, r.session_label)
	}
	if !wl_rex_is_default_window_label(r.window_label) && !wl_rex_eq_fold(r.window_label, proj_base) {
		push(&parts, &n, r.window_label)
	}
	if !wl_rex_is_default_block_label(r.block_label) {
		push(&parts, &n, r.block_label)
	}

	switch n {
	case 3:
		return fmt.tprintf("%s / %s / %s", parts[0], parts[1], parts[2])
	case 2:
		return fmt.tprintf("%s / %s", parts[0], parts[1])
	case 1:
		return parts[0]
	}

	if kind != .Shell && kind != .Generic do return tui_agent_display_name(kind)
	if !wl_rex_is_default_session_label(r.session_label) do return r.session_label
	if len(r.block_label) > 0 do return r.block_label
	return tui_agent_display_name(kind)
}

// Stable across launches, moves, and renames: keyed strictly by server identity + full block ID.
wl_rex_source_id :: proc(r: ^Wl_Rex_Pane) -> string {
	key := fmt.tprintf("%s\x00%s", r.server_id, r.block_id)
	return fmt.aprintf("rex:%016x", hash.fnv64a(transmute([]u8)key))
}

// Rex terminal panes as Diri 1.0-style sessions, reusing the same importer and deduplication.
wl_rex_as_scan :: proc(p: ^Wl_Plan) -> Diri1_Migration_Scan {
	scan := Diri1_Migration_Scan{found_diri1_dir = true}
	for &r in p.rex {
		kind, ok := diri1_map_agent_kind(r.agent)
		if !ok || len(r.agent) == 0 do kind = .Shell
		title := wl_rex_pane_title(&r, kind)
		proj_path := len(r.project_path) > 0 ? r.project_path : r.cwd
		// Leave project_name empty so add_or_select_project_folder reuses an existing project
		// or resolves the repo/folder display name consistently with History and Diri 1.0.
		append(&scan.sessions, Diri1_Migrated_Session{
			source_id    = wl_rex_source_id(&r),
			project_name = "",
			project_path = strings.clone(proj_path),
			title        = strings.clone(title),
			titled       = len(title) > 0 && title != tui_agent_display_name(kind),
			cwd          = strings.clone(r.cwd),
			agent        = kind,
			resume_id    = strings.clone(r.resume_id),
		})
	}
	return scan
}

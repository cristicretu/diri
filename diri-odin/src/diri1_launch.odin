package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// How a session that came from Diri 1.0 starts again: the agent's own resume command, with what
// 1.0 launched it with (its account folder, the arguments the user set for that agent, a custom
// executable), through a login shell as 1.0 did, so PATH and exported settings are the user's.
//
//   A conversation is only ever opened by its id. Without one the agent starts fresh and a line
//   says so; "continue the last one" is never used, because in a folder with several sessions it
//   opens someone else's. Pi is the exception: 1.0 gave every Pi session its own folder.
//   A Claude id that was never written to disk starts a conversation under that same id.
//   A missing folder or agent opens a shell with one line saying what is missing and the exact
//   command to run once it is back.
//
// Runs in the daemon (dt_spawn); what it needs travels in the terminal's meta, key "d1".

D1_Launch :: struct {
	sid:   string,   // Diri 1.0 session id
	bin:   string,   // executable instead of the agent's own (agents.json, custom manifest)
	name:  string,   // name of an agent Odin has no kind for
	args:  []string, // the user's launch arguments for this agent
	rargs: []string, // custom agent: its manifest's resume arguments, id filled in
	cfg:   string,   // the account's config folder
	store: string,   // the account's login store (Claude)
	sdir:  string,   // this session's own conversation folder (Pi)
	tp:    string,   // transcript path 1.0 recorded
	was:   string,   // the command a command tab ran
	bad_host: string, // it ran on another machine, and this isn't an address ssh takes
}

D1_Launch_Plan :: struct {
	argv:   [dynamic]string,
	cwd:    string,
	note:   string,         // printed above what starts
	agent:  Tui_Agent_Kind, // .Shell when only a shell could open
	resume: string,
	runs:   bool,           // an agent runs: its exit drops to the login shell
}

d1_launch_clone :: proc(l: D1_Launch, allocator := context.allocator) -> D1_Launch {
	list :: proc(a: []string, allocator := context.allocator) -> []string {
		if len(a) == 0 do return nil
		out := make([]string, len(a), allocator)
		for s, i in a do out[i] = strings.clone(s, allocator)
		return out
	}
	r: D1_Launch
	r.sid = strings.clone(l.sid, allocator)
	r.bin = strings.clone(l.bin, allocator)
	r.name = strings.clone(l.name, allocator)
	r.args = list(l.args, allocator)
	r.rargs = list(l.rargs, allocator)
	r.cfg = strings.clone(l.cfg, allocator)
	r.store = strings.clone(l.store, allocator)
	r.sdir = strings.clone(l.sdir, allocator)
	r.tp = strings.clone(l.tp, allocator)
	r.was = strings.clone(l.was, allocator)
	r.bad_host = strings.clone(l.bad_host, allocator)
	return r
}

d1_launch_destroy :: proc(l: ^D1_Launch) {
	for s in ([?]string{l.sid, l.bin, l.name, l.cfg, l.store, l.sdir, l.tp, l.was, l.bad_host}) do delete(s)
	for s in l.args do delete(s)
	for s in l.rargs do delete(s)
	delete(l.args)
	delete(l.rargs)
	l^ = {}
}

d1_launch_write :: proc(sb: ^strings.Builder, l: ^D1_Launch) {
	strings.write_string(sb, `{"sid":`)
	json_write_str(sb, l.sid)
	kv :: proc(sb: ^strings.Builder, k, v: string) {
		if len(v) == 0 do return
		fmt.sbprintf(sb, `,"%s":`, k)
		json_write_str(sb, v)
	}
	kl :: proc(sb: ^strings.Builder, k: string, a: []string) {
		if len(a) == 0 do return
		fmt.sbprintf(sb, `,"%s":[`, k)
		for s, i in a {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, s)
		}
		strings.write_byte(sb, ']')
	}
	kv(sb, "bin", l.bin)
	kv(sb, "name", l.name)
	kl(sb, "args", l.args)
	kl(sb, "rargs", l.rargs)
	kv(sb, "cfg", l.cfg)
	kv(sb, "store", l.store)
	kv(sb, "sdir", l.sdir)
	kv(sb, "tp", l.tp)
	kv(sb, "was", l.was)
	kv(sb, "bad_host", l.bad_host)
	strings.write_byte(sb, '}')
}

// Strings point into `o`.
d1_launch_read :: proc(o: json.Object) -> (l: D1_Launch) {
	list :: proc(o: json.Object, k: string) -> []string {
		a, ok := o[k].(json.Array)
		if !ok || len(a) == 0 do return nil
		out := make([dynamic]string, 0, len(a), context.temp_allocator)
		for v in a do if s, is_s := v.(json.String); is_s && len(s) < 4096 do append(&out, string(s))
		return out[:]
	}
	l.sid = json_obj_str(o, "sid", "")
	l.bin = json_obj_str(o, "bin", "")
	l.name = json_obj_str(o, "name", "")
	l.args = list(o, "args")
	l.rargs = list(o, "rargs")
	l.cfg = json_obj_str(o, "cfg", "")
	l.store = json_obj_str(o, "store", "")
	l.sdir = json_obj_str(o, "sdir", "")
	l.tp = json_obj_str(o, "tp", "")
	l.was = json_obj_str(o, "was", "")
	l.bad_host = json_obj_str(o, "bad_host", "")
	return
}

d1_launch_from_meta :: proc(meta: string) -> (l: D1_Launch, project: string, ok: bool) {
	v, err := json.parse(transmute([]u8)meta, allocator = context.temp_allocator)
	if err != .None do return
	o, is_obj := v.(json.Object)
	if !is_obj do return
	project = json_obj_str(o, "project", "")
	d, has := o["d1"].(json.Object)
	if !has do return
	return d1_launch_read(d), project, true
}

// ── Arguments ────────────────────────────────────────────────────────────────

// The arguments that open conversation `id`, from 1.0's manifests where they name one and from the
// CLIs' own help otherwise. False: this agent has no way to open a conversation by id.
d1_resume_args :: proc(agent: Tui_Agent_Kind, id: string, out: ^[dynamic]string) -> bool {
	if !diri1_is_safe_resume_id(id, agent == .Pi) do return false
	switch agent {
	case .Claude, .Gemini, .Cursor, .Droid, .Hermes, .Qoder:
		append(out, "--resume", id)
	case .Codex:
		append(out, "resume", id)
	case .Antigravity:
		append(out, "--conversation", id)
	case .Pi, .Kimi:
		append(out, "--session", id)
	case .OpenCode, .Kilo:
		append(out, "-s", id)
	case .Copilot:
		append(out, fmt.tprintf("--resume=%s", id))
	case .Amp, .Aider, .Cline, .Devin, .Grok, .Kiro, .Maki, .Shell, .Generic:
		return false
	}
	return true
}

// The user's launch arguments without any that pick a conversation themselves.
d1_strip_args :: proc(agent: Tui_Agent_Kind, args: []string, out: ^[dynamic]string) {
	skip := false
	for a, i in args {
		if skip {
			skip = false
			if len(a) > 0 && a[0] != '-' do continue
		}
		switch a {
		case "--continue", "--last":
			continue
		case "--resume", "--session-id", "--conversation", "--fork", "--session", "--session-dir":
			skip = true
			continue
		case "-c":
			if agent != .Codex && agent != .Kiro do continue
		case "resume", "fork":
			if i == 0 {
				skip = true
				continue
			}
		}
		append(out, a)
	}
}

d1_sh_quote :: proc(s: string) -> string {
	plain := len(s) > 0
	for b in transmute([]u8)s {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' || b == '/' || b == ':' || b == '=' || b == ',' || b == '@' || b == '+' || b >= 0x80) do plain = false
	}
	if plain do return s
	q, _ := strings.replace_all(s, "'", `'\''`, context.temp_allocator)
	return fmt.tprintf("'%s'", q)
}

d1_sh_join :: proc(args: []string) -> string {
	q := make([]string, len(args), context.temp_allocator)
	for a, i in args do q[i] = d1_sh_quote(a)
	return strings.join(q, " ", context.temp_allocator)
}

@(private = "file")
d1_is_dir :: proc(p: string) -> bool {
	fi, err := os.stat(p, context.temp_allocator)
	return err == nil && fi.type == .Directory
}

@(private = "file")
d1_is_exec :: proc(p: string) -> bool {
	fi, err := os.stat(p, context.temp_allocator)
	return err == nil && fi.type == .Regular && fi.mode & {.Execute_User, .Execute_Group, .Execute_Other} != {}
}

// Where a pane's own PATH finds `bin` (the same folders diri_pty_spawn puts first).
d1_find_bin :: proc(bin, home: string) -> string {
	when ODIN_OS == .Windows {
		// No execute bit to look at, and the file has an extension: claude.exe from its installer,
		// claude.cmd from npm. PATH already starts with the folders agents install to (posix_win32.c).
		if b := path_own(bin); strings.contains(b, "/") {
			if os.is_file(b) do return b
			k := strings.last_index_byte(b, '/')
			return bin_in_dir(b[:k], b[k + 1:])
		}
		if p := bin_in_dir(fmt.tprintf("%s/.local/bin", home), bin); len(p) > 0 do return p
		path := os.get_env("PATH", context.temp_allocator)
		for d in strings.split_iterator(&path, PATH_SEP) do if p := bin_in_dir(d, bin); len(p) > 0 do return p
		return ""
	} else {
		if strings.contains(bin, "/") do return d1_is_exec(bin) ? bin : ""
		for d in ([3]string{fmt.tprintf("%s/.local/bin", home), "/opt/homebrew/bin", "/usr/local/bin"}) {
			p := fmt.tprintf("%s/%s", d, bin)
			if d1_is_exec(p) do return p
		}
		path := os.get_env("PATH", context.temp_allocator)
		for d in strings.split_iterator(&path, ":") {
			if len(d) == 0 || d[0] != '/' do continue
			p := fmt.tprintf("%s/%s", strings.trim_right(d, "/"), bin)
			if d1_is_exec(p) do return p
		}
		return ""
	}
}

d1_expand_home :: proc(p, home: string) -> string {
	if p == "~" do return home
	if strings.has_prefix(p, "~/") do return fmt.tprintf("%s/%s", home, p[2:])
	return p
}

// Claude wrote this conversation: in the default folder, the account's, or where 1.0 saw it.
d1_claude_written :: proc(id: string, l: ^D1_Launch, home: string) -> bool {
	if len(l.tp) > 0 && strings.has_suffix(l.tp, fmt.tprintf("/%s.jsonl", id)) && os.exists(l.tp) do return true
	roots := [2]string{fmt.tprintf("%s/.claude/projects", home), ""}
	if len(l.cfg) > 0 do roots[1] = fmt.tprintf("%s/projects", strings.trim_right(d1_expand_home(l.cfg, home), "/"))
	for r in roots {
		if len(r) == 0 do continue
		ents, err := os.read_all_directory_by_path(r, context.temp_allocator)
		if err != nil do continue
		for e in ents do if os.exists(fmt.tprintf("%s/%s.jsonl", e.fullpath, id)) do return true
	}
	return false
}

// The account's variables, as 1.0 sets them, and the ones it clears so nothing overrides them.
@(private = "file")
d1_account_env :: proc(agent: Tui_Agent_Kind, l: ^D1_Launch, home: string, out: ^[dynamic]string) {
	if agent != .Claude && agent != .Codex do return
	if len(l.cfg) == 0 && len(l.store) == 0 do return
	append(out, "/usr/bin/env")
	for k in ([?]string{"CODEX_HOME", "CODEX_SQLITE_HOME", "CODEX_API_KEY", "OPENAI_API_KEY", "OPENAI_BASE_URL", "CLAUDE_CONFIG_DIR", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"}) do append(out, "-u", k)
	if agent == .Codex {
		append(out, fmt.tprintf("CODEX_HOME=%s", d1_expand_home(l.cfg, home)))
	} else if len(l.store) > 0 {
		append(out, fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", d1_expand_home(l.store, home)))
	} else {
		append(out, fmt.tprintf("CLAUDE_CONFIG_DIR=%s", d1_expand_home(l.cfg, home)))
	}
}

// ── Plan ─────────────────────────────────────────────────────────────────────

// Prints the note, starts the agent, or says it isn't installed. $1 note, $2 what to say when
// missing, $3 the program to look for, then the command.
D1_SH :: `n=$1; m=$2; b=$3; shift 3; [ -n "$n" ] && printf '%s\n\n' "$n"; command -v "$b" >/dev/null 2>&1 && exec "$@"; printf '%s\n' "$m"; exit 127`

// Shells whose `-l -i -c 'exec …'` is what 1.0 ran agents through.
d1_login_shell_ok :: proc(sh: string) -> bool {
	when ODIN_OS == .Windows do return false // Git for Windows sets SHELL; agents start directly here
	base := sh[strings.last_index_byte(sh, '/') + 1:]
	return slice.contains([]string{"sh", "bash", "zsh", "fish", "dash", "ksh"}, base) && d1_is_exec(sh)
}

// `use` is false when the ordinary launch does the same.
d1_launch_plan :: proc(agent: Tui_Agent_Kind, resume, cwd, project: string, l: ^D1_Launch, home, shell: string, mcp: []string = nil) -> (p: D1_Launch_Plan, use: bool) {
	none: D1_Launch
	has_d1 := l != nil
	l := l
	if l == nil do l = &none
	p.argv = make([dynamic]string, 0, 32, context.temp_allocator)
	p.agent = agent
	p.cwd = cwd
	p.resume = resume

	bin := l.bin
	if len(bin) == 0 && agent != .Shell && agent != .Generic {
		bin = !has_d1 && agent == .Gemini ? "agy" : string(term_manifest_binary(agent)) // Odin's own Gemini rows run agy
	}
	is_agent := len(bin) > 0

	cmd := make([dynamic]string, 0, 16, context.temp_allocator) // agent command, without the program
	fresh_note := ""
	if is_agent {
		name := len(l.name) > 0 ? l.name : tui_agent_display_name(agent)
		user := make([dynamic]string, 0, 8, context.temp_allocator)
		d1_strip_args(agent, l.args, &user)
		switch {
		case agent == .Claude:
			p.resume = ""
			if diri1_is_safe_resume_id(resume) {
				p.resume = resume
				if len(l.bad_host) > 0 || d1_claude_written(resume, l, home) do append(&cmd, "--resume", resume)
				else do append(&cmd, "--session-id", resume)
			} else {
				p.resume = dterm_new_uuid(context.temp_allocator)
				append(&cmd, "--session-id", p.resume)
				if has_d1 do fresh_note = name
			}
		case agent == .Pi && len(l.sdir) > 0 && d1_is_dir(l.sdir):
			append(&cmd, "--session-dir", l.sdir, "-c")
		case agent == .Aider:
			append(&cmd, "--restore-chat-history") // one history file per folder; Aider has no ids
		case len(l.rargs) > 0:
			append(&cmd, ..l.rargs)
		case !d1_resume_args(agent, resume, &cmd):
			if has_d1 do fresh_note = name
		}
		append(&cmd, ..user[:])
	}
	// What to type to do this by hand: no MCP arguments, they aren't part of it.
	by_hand :: proc(bin: string, env, cmd: []string) -> string {
		all := make([dynamic]string, 0, len(cmd) + 3, context.temp_allocator)
		for e in env do if strings.contains_rune(e, '=') do append(&all, e)
		append(&all, bin)
		append(&all, ..cmd)
		return d1_sh_join(all[:])
	}
	env := make([dynamic]string, 0, 32, context.temp_allocator)
	if is_agent do d1_account_env(agent, l, home, &env)

	if len(l.bad_host) > 0 {
		p.note = fmt.tprintf("This session ran on another machine, and Diri can't connect to its address: %s", l.bad_host)
		if is_agent {
			hand := by_hand(bin, env[:], cmd[:])
			if len(cwd) > 0 do hand = fmt.tprintf("cd %s && %s", d1_sh_quote(cwd), hand)
			p.note = fmt.tprintf("%s\r\nOn that machine, run: %s", p.note, hand)
		}
		p.cwd = home
		p.agent = .Shell
		p.resume = ""
		return p, true
	}
	if len(cwd) > 0 && !d1_is_dir(cwd) {
		p.cwd = home
		if len(project) > 0 && d1_is_dir(project) {
			p.cwd = project
		} else {
			up := cwd
			for len(up) > 1 {
				k := strings.last_index_byte(up, '/')
				if k <= 0 do break
				up = up[:k]
				if d1_is_dir(up) {
					p.cwd = up
					break
				}
			}
		}
		if !is_agent {
			p.note = fmt.tprintf("%s no longer exists, so this shell starts in %s.", cwd, p.cwd)
		} else {
			p.note = fmt.tprintf("This session's folder no longer exists: %s\r\nWhen the folder is back, run: cd %s && %s", cwd, d1_sh_quote(cwd), by_hand(bin, env[:], cmd[:]))
		}
		p.agent = .Shell
		p.resume = ""
		return p, true
	}
	if !is_agent {
		if len(l.was) > 0 {
			p.note = fmt.tprintf("This tab ran: %s", l.was)
			p.agent = .Shell
			return p, true
		}
		return p, false
	}
	found := d1_find_bin(bin, home)
	if !has_d1 && len(found) > 0 do return p, false
	if len(fresh_note) > 0 && has_d1 {
		p.note = fmt.tprintf("Diri 1.0 did not record which %s conversation this was, so this is a new one.", fresh_note)
	}
	missing := fmt.tprintf("%s is not installed on this %s. Once it is, run: %s", bin, "Mac" when ODIN_OS == .Darwin else "computer", by_hand(bin, env[:], cmd[:]))
	append(&cmd, ..mcp)
	if d1_login_shell_ok(shell) {
		inner := make([dynamic]string, 0, 64, context.temp_allocator)
		append(&inner, "/bin/sh", "-c", D1_SH, "sh", p.note, missing, bin)
		append(&inner, ..env[:])
		append(&inner, bin)
		append(&inner, ..cmd[:])
		append(&p.argv, shell, "-l", "-i", "-c", fmt.tprintf("exec %s", d1_sh_join(inner[:])))
		p.note = "" // the script prints it
		p.runs = true
		return p, true
	}
	if len(found) == 0 {
		p.note = missing
		p.agent = .Shell
		p.resume = ""
		return p, true
	}
	append(&p.argv, ..env[:])
	append(&p.argv, found)
	append(&p.argv, ..cmd[:])
	p.runs = true
	return p, true
}

// ── Start ────────────────────────────────────────────────────────────────────

D1_Started :: struct {
	agent:  Tui_Agent_Kind,
	resume: string, // temp
	runs:   bool,
}

// Starts `ts`. handled=false: the ordinary launch applies.
d1_launch :: proc(ts: ^Term_Session, agent: Tui_Agent_Kind, cwd, resume, meta: string) -> (st: D1_Started, handled, ok: bool) {
	l, project, has := d1_launch_from_meta(meta)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	shell := os.get_env("SHELL", context.temp_allocator)
	if len(shell) == 0 do shell = "/bin/zsh"
	// What term_inject.odin puts around an agent: variables in front, which a login shell passes on,
	// and arguments behind, which belong inside the shell's command.
	plain := ts.inj.plain
	env := make([dynamic]cstring, 0, 8, context.temp_allocator)
	mcp := make([dynamic]string, 0, 8, context.temp_allocator)
	in_args := false
	for a in term_inject_argv(ts, agent, {"\x01"}) {
		if a == nil do continue
		if a == "\x01" do in_args = true
		else if in_args do append(&mcp, string(a))
		else do append(&env, a)
	}
	p, use := d1_launch_plan(agent, resume, cwd, project, has ? &l : nil, home, shell, mcp[:])
	if !use {
		ts.inj.plain = plain // the ordinary launch asks again
		return
	}
	st = {p.agent, p.resume, p.runs}
	if len(p.note) > 0 {
		note := fmt.tprintf("%s\r\n\r\n", p.note)
		term_feed(ts, transmute([]u8)note)
	}
	if !p.runs do return st, true, term_session_spawn(ts, .Shell, p.cwd)
	term_end_mark_spawn(ts)
	ts.launch_agent = p.agent
	ts.agent_kind = p.agent
	ts.launch_cwd_len = copy(ts.launch_cwd_buf[:], p.cwd)
	if len(term_inject_id(ts)) == 0 do ts.inj.injected = false // run by the app: its retry knows nothing of 1.0's settings
	argv := make([dynamic]cstring, 0, len(env) + len(p.argv) + 1, context.temp_allocator)
	append(&argv, ..env[:])
	for a in p.argv do append(&argv, strings.clone_to_cstring(a, context.temp_allocator))
	append(&argv, nil)
	pid, mfd: i32 = -1, -1
	term_pty_keep_screen(ts)
	if diri_pty_spawn(raw_data(argv[:]), strings.clone_to_cstring(p.cwd, context.temp_allocator), i32(ts.primary.cols), i32(ts.primary.rows), &pid, &mfd) != 0 do return st, true, false
	ts.pid, ts.master_fd = pid, mfd
	if !ts.headless do diri_os_watch_extra_fd(mfd)
	return st, true, true
}

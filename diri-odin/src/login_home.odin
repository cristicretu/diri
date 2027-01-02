package diri

import "core:fmt"
import "core:os"
import "core:strings"

// ── The login one agent process runs on ──────────────────────────────────────
// Every agent keeps its login in its own folder, beside the conversations and settings. Each also has a
// way to be told where to look, for one process. LOGIN_RULES is that, a row per agent: an agent that gets
// a row can have an account per space, with nothing else to write for it.
//
//   Claude      CLAUDE_SECURESTORAGE_CONFIG_DIR names the login's folder; the rest stays in ~/.claude.
//   Grok Build  GROK_AUTH_PATH names the login file; the rest stays in ~/.grok.
//   Codex       CODEX_HOME names the whole folder, and CODEX_SQLITE_HOME the one with its databases.
//   Gemini      `agy --gemini_dir=` names the whole folder.
//
// Where the whole folder moves, the account's has its own login and links to everything else in the shared
// one, so a conversation goes on under another account. A link an agent wrote over with a file of its own
// (a settings file saved by renaming) is put back, with what it wrote kept in the shared folder.
//
// The account in use for everything (accounts.odin) runs in the shared folder as it is, as does the agent in
// a terminal: its login is the live file there, and only there. Any other account's is the one in its slot.
// So a login the agent renews is never renewed behind the back of a second copy. When someone signs in to
// another account from a terminal, the live file is that one's: the account runs from its slot then too.
//
// Checked with codex 0.172, grok 2.0.31 and agy 1.6.7: two at once, each with a made-up login, against a
// server that noted whose login every request had; then one's conversation opened as the other.

Login_Rule :: struct {
	name:  string,    // the agent, as a person calls it
	env:   string,    // the variable that says where
	file:  bool,      // `env` is the login file, not a folder
	flag:  string,    // or a flag, before the command
	with:  [2]string, // another variable: its name, and its value with %s for the shared folder
	home:  string,    // the shared folder, in HOME
	inner: string,    // the folder in it that has the login; "" = itself
	login: string,    // the login in an account's slot
	make:  []string,  // folders that must be the shared ones from the first run on
	own:   []string,  // never linked; "x*" starts with, "*x" has it anywhere
	share: []string,  // linked, though the name sounds like a login
}

@(rodata)
LOGIN_RULES := [Agent_Provider]Login_Rule{
	.Claude = {name = "Claude", env = "CLAUDE_SECURESTORAGE_CONFIG_DIR"},
	.Codex = {
		name = "Codex", env = "CODEX_HOME", with = {"CODEX_SQLITE_HOME", "%s"}, home = ".codex", login = "auth.json",
		make = {"sessions", "archived_sessions", "thread-writer-locks", "shell_snapshots"},
		own = {"models_cache.json", "cache", "cloud-*", "log", "tmp", "*.tmp", "*.sqlite", "ipc", "app-server-*", "process_manager"},
		share = {".credentials.json", "mcp-oauth*"}, // the MCP servers' logins
	},
	.Gemini = {
		name = "Gemini", flag = "--gemini_dir=%s", with = {"AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1"}, home = ".gemini", inner = "antigravity-cli", login = "antigravity-oauth-token",
		make = {"antigravity-cli/conversations", "antigravity-cli/brain"},
		own = {"google_accounts.json", "antigravity-unified-session", "daemon", "cache", "log", "cli.log", "crashes", "updater", "*.tmp", "*-wal", "*-shm"},
		share = {"mcp-oauth*"},
	},
	.Grok = {name = "Grok Build", env = "GROK_AUTH_PATH", file = true, home = ".grok", login = "auth.json"},
	.Acp = {},
}

// Diri keeps accounts for it.
login_has_accounts :: proc(p: Agent_Provider) -> bool {
	return len(LOGIN_RULES[p].name) > 0
}

// What a process is started with to run on an account.
Login_Run :: struct {
	env:  []string, // "K=V"
	flag: string,   // right after the program
}

// ── Where a login is ─────────────────────────────────────────────────────────

// The one the agent reads when it is told nothing.
login_live_path :: proc(home: string, p: Agent_Provider) -> string {
	if p == .Gemini do return gemini_token_path(home)
	r := &LOGIN_RULES[p]
	return fmt.tprintf("%s/%s/%s", home, r.home, r.login)
}

// The account's own: the newest, where a sign-in and a run leave it in different places.
login_slot_read :: proc(s: ^Accounts_Store, a: ^Account) -> (data: []u8, path: string, ok: bool) {
	dir := accounts_slot_dir(s, a)
	path = fmt.tprintf("%s/%s", dir, LOGIN_RULES[a.provider].login)
	if a.provider == .Gemini do path = login_newer(path, gemini_token_path(dir)) // `env HOME=<slot> agy login`, and its runs
	data, ok = acc_read_regular(path)
	return
}

@(private = "file")
login_mtime :: proc(path: string) -> i64 {
	fi, err := os.lstat(path, context.temp_allocator)
	return err == nil && fi.type == .Regular ? fi.modification_time._nsec : 0
}

@(private = "file")
login_newer :: proc(a, b: string) -> string {
	return login_mtime(b) > login_mtime(a) ? b : a
}

// Into Odin's own slot: a store read in place (Diri 1.0's) is never written. From here on the account
// uses its own slot, which holds the newer login.
login_slot_write :: proc(s: ^Accounts_Store, a: ^Account, data: []u8) -> bool {
	dir := accounts_own_slot_dir(s, a)
	acc_mkdirs(dir)
	if !acc_write_private(fmt.tprintf("%s/%s", dir, LOGIN_RULES[a.provider].login), data) do return false
	if len(a.store) > 0 do replace_str(&a.store, "")
	return true
}

// Whose it is, and its address. Nothing secret.
login_identity :: proc(p: Agent_Provider, data: []u8) -> (ident, email: string) {
	#partial switch p {
	case .Codex:  return accounts_codex_identity(data)
	case .Grok:   return accounts_grok_identity(data)
	case .Gemini:
		email = accounts_gemini_email(data)
		return email, email
	}
	return
}

// `a` is the one in use for everything and the live file is still its login: nobody has signed in to
// another account there, from a terminal. A live file that can't be read is left to the agent.
login_live_holds :: proc(s: ^Accounts_Store, a: ^Account) -> bool {
	if a == nil || s.active[a.provider] != a.id do return false
	live, there := acc_read_regular(login_live_path(accounts_home(s), a.provider))
	if !there do return true
	ident, email := a.ident, ""
	if data, _, ok := login_slot_read(s, a); ok do ident, email = login_identity(a.provider, data)
	if len(ident) == 0 && len(email) == 0 do return true // whose it is was never known
	who, at := login_identity(a.provider, live)
	return who == ident && (len(at) == 0 || len(email) == 0 || at == email) // colleagues share a Codex workspace
}

// The live file and the account's own copy are one login: the one renewed last goes into the other, so
// the copy is good on the day the live file is someone else's.
@(private = "file")
login_catch_up :: proc(s: ^Accounts_Store, a: ^Account) {
	if len(a.store) > 0 do return
	live := login_live_path(accounts_home(s), a.provider)
	at := login_mtime(live)
	data, path, ok := login_slot_read(s, a)
	now, have := acc_read_regular(live)
	if at == 0 || !ok || !have || string(now) == string(data) do return
	if who, _ := login_identity(a.provider, now); len(who) == 0 do return
	if login_mtime(path) > at do _ = acc_write_private(live, data)
	else do _ = login_slot_write(s, a, now)
}

// ── Starting a process on it ─────────────────────────────────────────────────

// `a` is the account's own folder or file, ready. `daemon` false only looks: the app leaves the accounts
// and the live files to the daemon, and can't run on an account the daemon hasn't taken over yet.
login_run :: proc(s: ^Accounts_Store, a: ^Account, daemon := true) -> (run: Login_Run, ok: bool) {
	if a == nil do return {}, true
	r := &LOGIN_RULES[a.provider]
	if a.provider == .Claude {
		if !a.builtin do run.env = login_list(fmt.tprintf("%s=%s", r.env, accounts_slot_dir(s, a)))
		return run, true
	}
	if login_live_holds(s, a) {
		if daemon do login_catch_up(s, a)
		return {}, true
	}
	if len(a.store) > 0 {
		if !daemon do return {}, false
		if data, _, have := login_slot_read(s, a); have && login_slot_write(s, a, data) do _ = accounts_save(s)
	}
	dir := accounts_own_slot_dir(s, a)
	acc_mkdirs(dir)
	if r.file {
		run.env = login_list(fmt.tprintf("%s=%s/%s", r.env, dir, r.login))
		return run, true
	}
	shared := fmt.tprintf("%s/%s", accounts_home(s), r.home)
	own := dir
	if len(r.inner) > 0 {
		own = fmt.tprintf("%s/%s", dir, r.home)
		login_place(s, a, fmt.tprintf("%s/%s", own, r.inner))
	}
	for m in r.make do acc_mkdirs(fmt.tprintf("%s/%s", shared, m))
	login_link(r, shared, own)
	if len(r.inner) > 0 do login_link(r, fmt.tprintf("%s/%s", shared, r.inner), fmt.tprintf("%s/%s", own, r.inner))

	env := make([dynamic]string, 0, 2, context.temp_allocator)
	if len(r.env) > 0 do append(&env, fmt.tprintf("%s=%s", r.env, own))
	if len(r.with[0]) > 0 {
		v, _ := strings.replace_all(r.with[1], "%s", shared, context.temp_allocator)
		append(&env, fmt.tprintf("%s=%s", r.with[0], v))
	}
	run.env = env[:]
	if len(r.flag) > 0 do run.flag = fmt.tprintf(r.flag, own)
	return run, true
}

@(private = "file")
login_list :: proc(one: string) -> []string {
	out := make([]string, 1, context.temp_allocator)
	out[0] = one
	return out
}

// Gemini's goes where agy looks in a folder, under both names: each agy reads only its own.
@(private = "file")
login_place :: proc(s: ^Accounts_Store, a: ^Account, dir: string) {
	acc_mkdirs(dir)
	data, path, ok := login_slot_read(s, a)
	if !ok || strings.has_prefix(path, dir) do return
	for n in ([2]string{"antigravity-oauth-token", "antigravity-oauth-token-unified"}) do _ = acc_write_private(fmt.tprintf("%s/%s", dir, n), data)
}

// Puts `run` on a command: its variables through /usr/bin/env, its flag right after the program.
login_run_argv :: proc(argv: ^[dynamic]cstring, run: Login_Run) {
	if len(argv) == 0 || argv[0] == nil do return
	c :: proc(s: string) -> cstring {return strings.clone_to_cstring(s, context.temp_allocator)}
	if len(run.env) > 0 {
		if string(argv[0]) != "/usr/bin/env" do inject_at(argv, 0, cstring("/usr/bin/env"))
		for e, i in run.env do inject_at(argv, 1 + i, c(e))
	}
	if len(run.flag) == 0 do return
	at := 0
	if string(argv[0]) == "/usr/bin/env" {
		at = 1
		for at < len(argv) && argv[at] != nil && strings.index_byte(string(argv[at]), '=') >= 0 do at += 1
	}
	if cli_argv_wrapped_at(argv[:], at) do at += CLI_WAIT_PATH_ARGS
	if at < len(argv) && argv[at] != nil do inject_at(argv, at + 1, c(run.flag))
}

// The same for a list of variables: `env` with the account's in place of any it has.
login_run_env :: proc(env: []string, run: Login_Run) -> []string {
	if len(run.env) == 0 do return env
	out := make([dynamic]string, 0, len(env) + len(run.env), context.temp_allocator)
	next: for e in env {
		for x in run.env do if strings.has_prefix(e, x[:strings.index_byte(x, '=') + 1]) do continue next
		append(&out, e)
	}
	append(&out, ..run.env)
	return out[:]
}

// A command of `bin` with the account's flag.
login_run_cmd :: proc(run: Login_Run, bin: string, args: ..string) -> []string {
	out := make([dynamic]string, 0, len(args) + 2, context.temp_allocator)
	append(&out, bin)
	if len(run.flag) > 0 do append(&out, run.flag)
	append(&out, ..args)
	return out[:]
}

// For the app's own questions to a CLI (limits.odin, model_refresh.odin). "" = the agent's own login.
// The app isn't told where a login is, so this reads what the daemon wrote. Any thread.
login_run_for :: proc(id: string) -> (run: Login_Run, ok: bool) {
	if len(id) == 0 do return {}, true
	s, a := login_account(id)
	if a == nil do return {}, false
	return login_run(s, a, daemon = false)
}

// The account as on disk, in temp memory.
login_account :: proc(id: string) -> (s: ^Accounts_Store, a: ^Account) {
	context.allocator = context.temp_allocator
	s = new(Accounts_Store)
	accounts_load(s, diri_ensure_data_dir())
	return s, accounts_find(s, id)
}

// The login file `id` runs on, for what reads it itself. "" id = the live one.
login_path_for :: proc(p: Agent_Provider, id: string) -> string {
	if len(id) > 0 do if s, a := login_account(id); a != nil && !login_live_holds(s, a) {
		_, path, _ := login_slot_read(s, a)
		return path
	}
	return login_live_path(os.get_env("HOME", context.temp_allocator), p)
}

// ── The links ────────────────────────────────────────────────────────────────

LOGIN_LINKS :: ".diri-links" // in an account's folder: the names that are links, a line each

// Not to be shared: what the rule says, and anything that sounds like a login, so one a new version of
// the agent adds stays apart too.
login_private :: proc(r: ^Login_Rule, name: string) -> bool {
	is :: proc(list: []string, name: string) -> bool {
		for x in list {
			if strings.has_suffix(x, "*") ? strings.has_prefix(name, x[:len(x) - 1]) : strings.has_prefix(x, "*") ? strings.contains(name, x[1:]) : name == x do return true
		}
		return false
	}
	if is(r.own, name) do return true
	low := strings.to_lower(name, context.temp_allocator)
	for w in ([3]string{"auth", "token", "cred"}) do if strings.contains(low, w) do return !is(r.share, name)
	return false
}

@(private = "file")
login_link :: proc(r: ^Login_Rule, shared, own: string) {
	acc_mkdirs(own)
	list, err := os.read_all_directory_by_path(shared, context.temp_allocator)
	if err != nil do return
	marks := fmt.tprintf("%s/%s", own, LOGIN_LINKS)
	before, _ := acc_read_regular(marks)
	lines := strings.concatenate({"\n", string(before)}, context.temp_allocator)
	now := strings.builder_make(context.temp_allocator)
	for fi in list {
		if fi.name == r.inner || login_private(r, fi.name) || (fi.type != .Regular && fi.type != .Directory && fi.type != .Symlink) do continue
		from, to := fmt.tprintf("%s/%s", shared, fi.name), fmt.tprintf("%s/%s", own, fi.name)
		mine := strings.contains(lines, fmt.tprintf("\n%s\n", fi.name))
		if login_link_one(from, to, fi, mine) do fmt.sbprintf(&now, "%s\n", fi.name)
	}
	when ODIN_OS == .Windows { // a hard link outlives the file: what was deleted from the shared folder goes here too
		had := string(before)
		for name in strings.split_lines_iterator(&had) {
			to := fmt.tprintf("%s/%s", own, name)
			if len(name) > 0 && !os.exists(fmt.tprintf("%s/%s", shared, name)) && login_mtime(to) != 0 do _ = os.remove(to)
		}
	}
	if strings.to_string(now) != string(before) do _ = acc_write_private(marks, now.buf[:])
}

// `mine`: it was a link when this last ran.
@(private = "file")
login_link_one :: proc(from, to: string, src: os.File_Info, mine: bool) -> bool {
	fi, err := os.lstat(to, context.temp_allocator)
	if err == nil {
		if fi.type == .Symlink do return true
		if mine && fi.type == .Regular && src.type == .Regular {
			if fi.size == src.size && fi.modification_time == src.modification_time do return true // a hard link (Windows)
			if fi.modification_time._nsec > src.modification_time._nsec { // the agent saved over it
				data, rerr := os.read_entire_file_from_path(to, context.temp_allocator)
				if rerr != nil || !acc_write_private(from, data) do return false
			}
			if os.remove(to) != nil do return false
		} else if os.remove(to) != nil { // what a sign-in left here; an empty folder goes too
			if os.rename(to, fmt.tprintf("%s.before", to)) != nil do return false
		}
	}
	if os.symlink(from, to) == nil do return true
	when ODIN_OS == .Windows { // symbolic links need a permission there; these don't
		if src.type != .Directory do return os.link(from, to) == nil
		a, _ := strings.replace_all(from, "/", "\\", context.temp_allocator)
		b, _ := strings.replace_all(to, "/", "\\", context.temp_allocator)
		st, _, _, perr := proc_exec(os.Process_Desc{command = {"cmd.exe", "/c", "mklink", "/J", b, a}}, context.temp_allocator, timeout_ms = 5000)
		return perr == nil && st.exited && st.exit_code == 0
	} else {
		_, now := os.lstat(to, context.temp_allocator)
		return now == nil // another process made it just now
	}
}

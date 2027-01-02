package diri

// Keeps the model catalog (model_catalog.odin) up to date. Each provider refreshes on its own, side
// by side with the others, and shows as soon as it answers:
//
//   look   Which CLI is installed and whose login it uses. A few small files, no processes.
//   probe  Ask the CLI. Only when its list is an hour old, the account or the CLI changed since it
//          was read, or there is none yet.
//
// A switch shows the list that account had last time (`model-lists/`), or "Loading models", until the
// CLI has answered. A CLI that fails keeps the list it gave before and is asked again five minutes later.
//
// Each list is that of the account the open chat uses (models_follow_chat), which can differ from space to
// space. An account never asked before shows the list that was there until its own arrives;
// that list is never kept as its own (fetched_at stays 0), and goes if the CLI can't answer.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

MODEL_LOOK_SECS  :: 10 // opening the picker again and again doesn't look each time
MODEL_LISTS_KEPT :: 8  // other accounts' lists kept, per provider
MODEL_MIXES_KEPT :: 32 // banks an account is looked up in

// The providers with a CLI of their own. ACP agents are found by models_check_acp.
MODEL_CLI_PROVIDERS :: [4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}

Model_Look :: struct {
	account, cli: u64,    // Model_Source's
	id:           string, // the account asked as, "" = the one in use for everything
}

@(private = "file")
Model_Fetch :: struct { // main thread
	running:       bool,
	again, forced: bool, // asked for while one ran
	looked, tried: i64,
}
@(private = "file") g_model_fetch:   [Agent_Provider]Model_Fetch
@(private = "file") g_model_started: bool // this process keeps the catalog (the app, not the daemon)

@(private = "file")
Model_Job :: struct {
	p:       Agent_Provider,
	force:   bool,
	id:      [64]u8, // the account asked as, "" = the one in use for everything (models_follow)
	id_len:  int,
	prev:    ^Model_Bank, // published when the job started
	// What the work procs found. Temp memory, good until the done proc returns (bg_temp.odin).
	look:    Model_Look,
	newer:   bool, // the CLI has something new since our list was read
	saved:   ^Model_Bank, // the account's list from last time
	status:  Model_Provider_Status,
	entries: [dynamic]Model_Entry,
	live:    bool,
	moved:   bool, // the account changed while the CLI answered
}

// ── When ────────────────────────────────────────────────────────────────────

// Looks at every provider, and asks the ones that are due. `force` (a CLI just changed) asks them
// all, right after any answer under way. Main thread only; never blocks.
models_refresh_maybe :: proc(force := false) {
	when ODIN_TEST {
		return
	}
	g_model_started = true
	codex_update_check_maybe() // codex_update.odin
	now := time.to_unix_seconds(time.now())
	for p in MODEL_CLI_PROVIDERS {
		f := &g_model_fetch[p]
		if !force && (f.running || now - f.looked < MODEL_LOOK_SECS) do continue
		model_fetch_start(p, force)
	}
	for &x in g_model_extras do model_extra_maybe(&x, force, now)
}

// The accounts changed: look again now. Main thread.
models_account_changed :: proc() {
	if !g_model_started do return
	for p in MODEL_CLI_PROVIDERS do model_fetch_start(p, false)
}

// A sign-in or install of `p` is under way (chip_need.odin): look again if it has been a while, so
// the new login or CLI shows once it is there. `ask` also asks the CLI, for a login the look can't
// tell from the one before. Main thread.
models_look_again :: proc(p: Agent_Provider, ask: bool) {
	when ODIN_TEST {
		return
	}
	if !g_model_started do return
	f := &g_model_fetch[p]
	if ask {
		model_fetch_start(p, true)
		return
	}
	if f.running || time.to_unix_seconds(time.now()) - f.looked < MODEL_LOOK_SECS do return
	model_fetch_start(p, false)
}

models_loading :: proc(p: Agent_Provider) -> bool {
	return g_model_fetch[p].running
}

// ── Whose list ──────────────────────────────────────────────────────────────

// The lists of the accounts seen since the app started, so going back and forth between two spaces
// shows each at once, and publishes the same bank again rather than a new one (they are never freed).
// Spaces can differ in several agents, so an account has a bank for each mix of the others' it was seen with.
@(private = "file")
Model_Seen :: struct {
	id:            string, // "" = the account in use for everything
	bank:          ^Model_Bank,
	had:           [dynamic; MODEL_MIXES_KEPT]^Model_Bank,
	looked, tried: i64,
}
@(private = "file")
Model_Whose :: struct {
	id:     [64]u8, // whose list shows; main thread
	id_len: int,
	seen:   [dynamic; MODEL_LISTS_KEPT]Model_Seen,
}
when ODIN_TEST {
	@(private = "file", thread_local) g_model_whose: [Agent_Provider]Model_Whose
} else {
	@(private = "file") g_model_whose: [Agent_Provider]Model_Whose
}

// The account of `p` whose models and sign-in the composer shows; nil = no accounts set up.
models_account :: proc(p: Agent_Provider) -> ^Account {
	s, g := &g_accounts_view.store, &g_model_whose[p]
	if a := accounts_find(s, string(g.id[:g.id_len])); a != nil && a.provider == p do return a
	return accounts_find(s, s.active[p])
}

// Once a frame, before anything asks for the models: each agent's are those of the account the open chat's
// next message to it uses. Main thread.
models_follow_chat :: proc(app: ^App_State) {
	th := app_active_store_thread(app)
	if th == nil && app.active_agent >= 0 do return // a terminal or a page: as it was
	h := th == nil ? ckm_host() : -1
	now := time.to_unix_seconds(time.now())
	for p in MODEL_CLI_PROVIDERS {
		// A space or host can choose a login even when the CLI had no default to import.
		if len(g_accounts_view.store.accounts) == 0 && g_model_whose[p].id_len == 0 do continue
		c := th != nil ? chat_account_of(app, p, th) : chat_account_view(p, app.new_chat_group, h >= 0 ? g_remote.hosts[h].name : "")
		models_follow(p, c.use != nil ? c.use.id : accounts_view_active(p), now) // a host's own login says nothing of its models
	}
}

models_follow :: proc(p: Agent_Provider, id: string, now: i64) {
	g := &g_model_whose[p]
	if string(g.id[:g.id_len]) == id || len(id) > len(g.id) do return
	f := &g_model_fetch[p]
	cur := models_bank()
	was := models_seen(p, string(g.id[:g.id_len]))
	// Another account's list standing in is not this one's to remember.
	if was != nil && (cur.src[p].fetched_at > 0 || cur.status[p] != .Ok) {
		was.bank, was.looked, was.tried = cur, f.looked, f.tried
		models_seen_add(was, cur)
	}
	g.id_len = copy(g.id[:], id)
	to := models_seen(p, id)
	f.looked, f.tried = 0, 0
	if to != nil && to.bank != nil {
		f.looked, f.tried = to.looked, to.tried
		then := to.bank
		to.bank = nil
		for b in to.had do if models_bank_fits(cur, then, b, p) { to.bank = b; break }
		if to.bank == nil do to.bank = models_bank_back(cur, then, p, runtime.heap_allocator())
		models_seen_add(to, to.bank)
		models_bank_publish(to.bank)
	}
	if g_model_started && (f.running || now - f.looked >= MODEL_LOOK_SECS) do model_fetch_start(p, false)
}

// Its place among those seen; nil when there is no room.
@(private = "file")
models_seen :: proc(p: Agent_Provider, id: string) -> ^Model_Seen {
	g := &g_model_whose[p]
	for &x in g.seen do if x.id == id do return &x
	if len(g.seen) >= cap(g.seen) do return nil
	append(&g.seen, Model_Seen{id = strings.clone(id, runtime.heap_allocator())})
	return &g.seen[len(g.seen) - 1]
}

@(private = "file")
models_seen_add :: proc(x: ^Model_Seen, b: ^Model_Bank) {
	for y in x.had do if y == b do return
	if len(x.had) == cap(x.had) do ordered_remove(&x.had, 0)
	append(&x.had, b)
}

// `b` has `p` as in `then` and everything else as in `cur`.
@(private = "file")
models_bank_fits :: proc(cur, then, b: ^Model_Bank, p: Agent_Provider) -> bool {
	for q in Agent_Provider {
		of := q == p ? then : cur
		if b.src[q] != of.src[q] || b.status[q] != of.status[q] do return false
		i := 0 // the same models to pick
		for &s in b.specs[:b.listed] {
			if s.provider != q do continue
			for i < of.listed && of.specs[i].provider != q do i += 1
			if i >= of.listed || of.specs[i].id != s.id do return false
			i += 1
		}
		for i < of.listed && of.specs[i].provider != q do i += 1
		if i < of.listed do return false
	}
	next: for &s in cur.specs[:cur.count] { // a name a chat beside this one may need
		for &x in b.specs[:b.count] do if x.id == s.id do continue next
		return false
	}
	return true
}

// `p` as it was in `then`, everything else as now: `then` itself when nothing else has changed.
models_bank_back :: proc(cur, then: ^Model_Bank, p: Agent_Provider, allocator := context.allocator) -> ^Model_Bank {
	if models_bank_fits(cur, then, then, p) do return then
	list := make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	model_bank_entries(then, p, &list)
	models_add_names(cur, p, &list)
	return model_bank_with(cur, p, list[:], then.status[p], then.src[p], allocator)
}

// The models `b` knows, as names only: a chat in another space may be using one this account hasn't.
// The bank keeps an ID once, the listed one first.
@(private = "file")
models_add_names :: proc(b: ^Model_Bank, p: Agent_Provider, list: ^[dynamic]Model_Entry) {
	n := len(list)
	model_bank_entries(b, p, list)
	for &e in list[n:] do e.listed = false
}

// The job asked as another account than the one that shows now.
@(private = "file")
model_job_past :: proc(j: ^Model_Job) -> bool {
	g := &g_model_whose[j.p]
	return string(j.id[:j.id_len]) != string(g.id[:g.id_len])
}

// Given what a look found: is it another account than the list's, and should the CLI be asked?
models_due :: proc(status: Model_Provider_Status, src: Model_Source, look: Model_Look, newer, force: bool, now, tried: i64) -> (switched, ask: bool) {
	switched = src.account != 0 && look.account != src.account
	if force || switched || (src.account != 0 && look.cli != src.cli) do return switched, true
	if now - tried < MODEL_RETRY_SECS do return false, false
	age := now - src.fetched_at
	return false, status != .Ok || src.account == 0 || newer || src.fetched_at <= 0 || age < 0 || age >= MODEL_CACHE_TTL_SECS
}

@(private = "file")
model_fetch_start :: proc(p: Agent_Provider, force: bool) {
	f := &g_model_fetch[p]
	if f.running {
		f.again = true
		f.forced |= force
		return
	}
	f.running = true
	f.looked = time.to_unix_seconds(time.now())
	j := new(Model_Job, runtime.heap_allocator())
	j.p, j.force, j.prev = p, force, models_bank()
	j.id, j.id_len = g_model_whose[p].id, g_model_whose[p].id_len
	diri_os_dispatch_async_bg(model_look_work, model_look_done, j)
}

@(private = "file")
model_fetch_end :: proc(j: ^Model_Job) {
	f := &g_model_fetch[j.p]
	f.running = false
	again, forced := f.again, f.forced
	f.again, f.forced = false, false
	if again do model_fetch_start(j.p, forced)
	free(j, runtime.heap_allocator())
	diri_os_request_render()
}

// ── Look ────────────────────────────────────────────────────────────────────

@(private = "file")
model_look_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := (^Model_Job)(ctx)
	id := string(j.id[:j.id_len])
	j.look = models_look(j.p, id)
	old := j.prev.src[j.p]
	#partial switch j.p {
	case .Codex:  j.newer = models_codex_cache_newer(old.fetched_at, id)
	case .Claude: j.newer = j.look.cli != 0 && claude_facts().cli != j.look.cli // this build hasn't said what it can do
	}
	if old.account != 0 && old.account != j.look.account {
		if j.prev.status[j.p] == .Ok && old.fetched_at > 0 do models_list_keep(j.prev, j.p)
		j.saved = models_list_kept(j.p, j.look.account)
	}
}

@(private = "file")
model_look_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := (^Model_Job)(ctx)
	if model_job_past(j) { // models_follow has asked for a look as the other one
		model_fetch_end(j)
		return
	}
	cur := models_bank()
	f := &g_model_fetch[j.p]
	now := time.to_unix_seconds(time.now())
	switched, ask := models_due(cur.status[j.p], cur.src[j.p], j.look, j.newer, j.force, now, f.tried)
	if switched {
		cur = models_bank_switched(cur, j.p, j.look.account, j.saved, runtime.heap_allocator())
		models_bank_publish(cur)
		// Its own list from within the hour is good: two spaces side by side don't ask at every turn.
		_, ask = models_due(cur.status[j.p], cur.src[j.p], j.look, j.newer, j.force, now, 0)
		models_cache_save()
		diri_os_request_render()
	}
	if !ask {
		model_fetch_end(j)
		return
	}
	f.tried = now
	diri_os_dispatch_async_bg(model_probe_work, model_probe_done, j)
}

models_look :: proc(p: Agent_Provider, id := "") -> (l: Model_Look) {
	l.account, l.id = models_account_key(p, id), id
	l.cli = models_cli_key(models_cli_bin(p))
	return
}

// The CLI Diri runs for `p`: the one chosen in Settings, else the one on the PATH.
@(private = "file")
models_cli_bin :: proc(p: Agent_Provider) -> string {
	if p == .Grok do return grok_find_cli(wait_shell = true).path
	when !ODIN_TEST {
		if own := agent_defaults_binary_path(p); len(own) > 0 {
			if path := agent_defaults_expand_path(own, context.temp_allocator); path_abs(path) && cli_is_exec_file(path) do return path
		}
	}
	return cli_find_bin(agent_provider_bin_name(p), wait_shell = true)
}

// A CLI build: the real file's path, size and date, and the package.json it came with (npm gives
// every file the same date). 0 = not installed.
models_cli_key :: proc(bin: string) -> u64 {
	if len(bin) == 0 do return 0
	real := wtc_realpath(bin)
	fi, err := os.stat(real, context.temp_allocator)
	if err != nil do return 0
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "%s|%d|%d", real, fi.size, time.to_unix_nanoseconds(fi.modification_time))
	dir := real
	for _ in 0 ..< 3 {
		dir = filepath.dir(dir)
		pkg := model_read_file(fmt.tprintf("%s/package.json", dir), 256 << 10)
		if len(pkg) == 0 do continue
		strings.write_string(&sb, pkg)
		break
	}
	return max(text_hash(strings.to_string(sb)), 1)
}

// Whose models `p` lists: the account's IDs and what else decides it, as a hash. Never 0. Keys and
// tokens only count as there or not there. `id`: the account, "" = the one in use for everything.
models_account_key :: proc(p: Agent_Provider, id := "") -> (key: u64) {
	sb := strings.builder_make(context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	env :: proc(sb: ^strings.Builder, names: []string, value: bool) {
		for n in names {
			v := os.get_env(n, context.temp_allocator)
			fmt.sbprintf(sb, "|%s", value ? v : len(v) > 0 ? "set" : "")
		}
	}
	strings.write_string(&sb, provider_name(p))
	#partial switch p {
	case .Claude:
		s, a := login_account(id) // the daemon writes it before it says so
		if a == nil do a = accounts_find(s, s.active[.Claude])
		if a != nil && !a.builtin {
			slot := accounts_slot_dir(s, a)
			email, _ := accounts_claude_email(fmt.tprintf("%s/.claude.json", slot))
			if len(email) == 0 do email, _ = diri1_claude_store_identity(slot)
			fmt.sbprintf(&sb, "|%s|%s|%s", a.id, slot, email)
		} else {
			dir := os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator)
			if len(dir) == 0 do dir = home
			strings.write_string(&sb, models_claude_login(model_read_file(fmt.tprintf("%s/.claude.json", dir), 64 << 20)))
		}
		env(&sb, {"ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"}, false)
		env(&sb, {"ANTHROPIC_BASE_URL", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"}, true)
	case .Codex:
		auth := model_read_file(len(id) > 0 ? login_path_for(p, id) : fmt.tprintf("%s/auth.json", models_codex_home()), 1 << 20)
		who, email := accounts_codex_identity(transmute([]u8)auth)
		fmt.sbprintf(&sb, "|%v|%s|%s", len(auth) > 0, who, email)
		if v, err := json.parse_string(auth, allocator = context.temp_allocator); err == .None {
			if o, is_o := v.(json.Object); is_o do fmt.sbprintf(&sb, "|%v", len(json_obj_str(o, "OPENAI_API_KEY", "")) > 0)
		}
	case .Gemini:
		token := model_read_file(login_path_for(p, id), 1 << 20)
		fmt.sbprintf(&sb, "|%v|%s", len(token) > 0, accounts_gemini_email(transmute([]u8)token))
		env(&sb, {"GEMINI_API_KEY"}, false)
	case .Grok:
		for f in ([2]string{login_path_for(p, id), fmt.tprintf("%s/.cursor/sdk/auth.json", home)}) {
			who, email := accounts_grok_identity(transmute([]u8)model_read_file(f, 1 << 20))
			fmt.sbprintf(&sb, "|%s|%s", who, email)
		}
		fmt.sbprintf(&sb, "|%v", len(grok_cursor_api_key(home)) > 0)
	}
	return max(text_hash(strings.to_string(sb)), 1)
}

// The account record in a .claude.json. The file holds every project too and can be megabytes, so
// only the record is parsed.
models_claude_login :: proc(text: string) -> string {
	at := strings.index(text, `"oauthAccount":`)
	if at < 0 do return "|signed out"
	rest := strings.trim_left_space(text[at + len(`"oauthAccount":`):])
	if len(rest) == 0 || rest[0] != '{' do return "|signed out"
	depth, quoted := 0, false
	for i := 0; i < len(rest); i += 1 {
		c := rest[i]
		if quoted {
			if c == '\\' do i += 1
			else if c == '"' do quoted = false
			continue
		}
		switch c {
		case '"': quoted = true
		case '{': depth += 1
		case '}':
			depth -= 1
			if depth > 0 do continue
			v, err := json.parse_string(rest[:i + 1], allocator = context.temp_allocator)
			if err != .None do return "|signed out"
			o, is_o := v.(json.Object)
			if !is_o do return "|signed out"
			return fmt.tprintf("|%s|%s|%s", json_obj_str(o, "accountUuid", ""), json_obj_str(o, "organizationUuid", ""), json_obj_str(o, "emailAddress", ""))
		}
	}
	return "|signed out"
}

@(private = "file")
model_read_file :: proc(path: string, max_bytes: i64) -> string {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > max_bytes do return ""
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	return rerr == nil ? string(data) : ""
}

// ── Ask ─────────────────────────────────────────────────────────────────────

@(private = "file")
model_probe_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := (^Model_Job)(ctx)
	id := string(j.id[:j.id_len])
	j.look = models_look(j.p, id)
	j.entries = make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	old := j.prev.src[j.p].account
	j.status, j.live = models_probe(j.p, j.look, old == 0 || old == j.look.account, &j.entries)
	now_account := models_account_key(j.p, id)
	j.moved = now_account != j.look.account
}

@(private = "file")
model_probe_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	j := (^Model_Job)(ctx)
	if model_job_past(j) {
		// The one that shows now is looked at next.
	} else if j.moved {
		// The answer may be either account's. Ask again as the one that is active now.
		g_model_fetch[j.p].again = true
		g_model_fetch[j.p].forced |= j.force
	} else {
		now := time.to_unix_seconds(time.now())
		models_bank_publish(models_bank_answered(models_bank(), j.p, j.look, j.status, j.entries[:], j.live, now, runtime.heap_allocator()))
		models_cache_save()
	}
	model_fetch_end(j)
}

// Asks `p`'s CLI for its models. `live` is false for a list read from a file because the CLI didn't
// answer: it shows, and the CLI is asked again soon. `same_account` says that file can be trusted.
models_probe :: proc(p: Agent_Provider, look: Model_Look, same_account: bool, out: ^[dynamic]Model_Entry) -> (status: Model_Provider_Status, live: bool) {
	#partial switch p {
	case .Claude: return models_probe_claude(out, look), true
	case .Codex:  return models_probe_codex(out, same_account, look.id)
	case .Gemini: return models_probe_agy(out, look.id), true
	case .Grok:   return models_probe_grok(out, look.id), true // grok_build.odin
	}
	return .Unavailable, true
}

CLAUDE_INIT_REQUEST :: `{"type":"control_request","request_id":"diri-models","request":{"subtype":"initialize"}}` + "\n" +
	`{"type":"control_request","request_id":"diri-settings","request":{"subtype":"get_settings"}}` + "\n"

models_probe_claude :: proc(out: ^[dynamic]Model_Entry, look := Model_Look{}) -> Model_Provider_Status {
	bin := models_cli_bin(.Claude)
	if len(bin) == 0 do return .Unavailable
	run, known := login_run_for(look.id)
	if !known do return .Failed
	env := login_run_env(cli_probe_env(filepath.dir(bin), wait_shell = true), run)
	// Serialize OAuth refresh across processes (app probe vs daemon turns) when token is near expiry.
	cfg_dir, is_def, non_oauth := claude_refresh_config_dir_for_env(env)
	rlock, _ := claude_refresh_lock_acquire_blocking(cfg_dir, is_def, non_oauth)
	defer claude_refresh_lock_release(&rlock)

	// No hooks, MCP servers or session file: this only asks the CLI which models it offers.
	text, code, ok := run_capture_timed(
		{bin, "-p", "--no-session-persistence", "--strict-mcp-config", "--settings", `{"disableAllHooks":true}`,
		 "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"},
		CLAUDE_INIT_REQUEST, diri_ensure_data_dir(), env, MODEL_PROBE_TIMEOUT,
	)
	_ = claude_refresh_settle_blocking(cfg_dir)
	claude_refresh_lock_release(&rlock)
	if !ok do return .Failed
	start := len(out)
	if facts, said := claude_facts_from_init(text, look.cli); said do claude_facts_save(facts) // claude_cli.odin
	listed := models_parse_claude_init(text, out, context.temp_allocator)
	if models_claude_signed_out(text) do return .Signed_Out
	if listed {
		// It said nothing about the models Diri adds, so each is asked about: no prompt is sent.
		for &e in out[start:] {
			if !e.listed || models_claude_named(text, e.id) do continue
			answer, _, answered := run_capture_timed(
				{bin, "-p", "--no-session-persistence", "--strict-mcp-config", "--model", e.id, "--settings", `{"disableAllHooks":true,"fastMode":true}`,
				 "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"},
				CLAUDE_INIT_REQUEST, diri_ensure_data_dir(), env, MODEL_PROBE_TIMEOUT,
			)
			if answered && models_claude_fast_answer(answer) do e.supports += {.Fast}
		}
		return .Ok
	}
	return code == 0 ? .Empty : .Failed
}

@(private = "file")
models_codex_home :: proc() -> string {
	if own := os.get_env("CODEX_HOME", context.temp_allocator); len(own) > 0 do return own
	return fmt.tprintf("%s/.codex", os.get_env("HOME", context.temp_allocator))
}

// The folder Codex keeps an account's own files in, "" id = the one in use for everything.
@(private = "file")
models_codex_dir :: proc(id: string) -> string {
	if len(id) > 0 do if s, a := login_account(id); a != nil && !login_live_holds(s, a) do return accounts_own_slot_dir(s, a)
	return models_codex_home()
}

models_codex_cache_newer :: proc(fetched_at: i64, id := "") -> bool {
	if fetched_at <= 0 do return false
	fi, err := os.stat(fmt.tprintf("%s/models_cache.json", models_codex_dir(id)), context.temp_allocator)
	if err != nil do return false
	return time.to_unix_seconds(fi.modification_time) > fetched_at
}

CODEX_MODELS_REQUEST :: `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"diri","version":"1.0"}}}` + "\n" +
	`{"jsonrpc":"2.0","method":"initialized"}` + "\n" +
	`{"jsonrpc":"2.0","id":2,"method":"account/read","params":{"refreshToken":false}}` + "\n" +
	`{"jsonrpc":"2.0","id":3,"method":"model/list","params":{"limit":500,"includeHidden":true}}` + "\n"

models_probe_codex :: proc(out: ^[dynamic]Model_Entry, same_account: bool, id := "") -> (status: Model_Provider_Status, live: bool) {
	bin := models_cli_bin(.Codex)
	if len(bin) > 0 {
		run, known := login_run_for(id)
		if !known do return .Failed, true
		text, _ := limits_run_cli(login_run_cmd(run, bin, "app-server"), login_run_env(cli_probe_env(filepath.dir(bin), wait_shell = true), run), CODEX_MODELS_REQUEST,
			`{"id":2,`, false, i64(time.duration_milliseconds(MODEL_PROBE_TIMEOUT)), marker2 = `{"id":3,`)
		listed, signed_out := models_parse_codex_appserver(text, out, context.temp_allocator)
		if signed_out do return .Signed_Out, true
		if listed do return .Ok, true
	}
	if same_account {
		if models_parse_codex_cache(model_read_file(fmt.tprintf("%s/models_cache.json", models_codex_dir(id)), 16 << 20), out, context.temp_allocator) do return .Ok, len(bin) == 0
	}
	return len(bin) > 0 ? .Failed : .Unavailable, true
}

models_probe_agy :: proc(out: ^[dynamic]Model_Entry, id := "") -> Model_Provider_Status {
	bin := models_cli_bin(.Gemini)
	if len(bin) == 0 do return .Unavailable
	run, known := login_run_for(id)
	if !known do return .Failed
	text, code, ok := run_capture_timed(login_run_cmd(run, bin, "models"), "", diri_ensure_data_dir(), login_run_env(cli_probe_env(filepath.dir(bin), wait_shell = true), run), MODEL_PROBE_TIMEOUT, with_err = true)
	if !ok do return .Failed
	if models_parse_agy_list(text, out, context.temp_allocator) do return .Ok
	if code == 0 do return .Empty
	return contains_ci(text, "sign in") || contains_ci(text, "not signed in") ? .Signed_Out : .Failed
}

// ── Publish ─────────────────────────────────────────────────────────────────

// The catalog once `p` has answered (or failed to).
models_bank_answered :: proc(cur: ^Model_Bank, p: Agent_Provider, look: Model_Look, status: Model_Provider_Status, entries: []Model_Entry, live: bool, now: i64, allocator := context.allocator) -> ^Model_Bank {
	was := cur.src[p]
	src := Model_Source{now, look.account, look.cli}
	if status == .Ok {
		entries := entries
		if p == .Claude {
			all := make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
			append(&all, ..entries)
			models_add_names(cur, p, &all)
			entries = all[:]
		}
		if !live do src.fetched_at = now - MODEL_CACHE_TTL_SECS // due again at the next retry
		return model_bank_with(cur, p, entries, .Ok, src, allocator)
	}
	old := make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	model_bank_entries(cur, p, &old)
	if (status == .Failed || status == .Empty) && cur.status[p] == .Ok && (was.account == 0 || was.account == look.account && was.fetched_at > 0) {
		src.fetched_at = was.fetched_at
		return model_bank_with(cur, p, old[:], .Ok, src, allocator)
	}
	// Nothing to pick, but chats that used these models keep their names.
	append(&old, ..entries)
	for &e in old do e.listed = false
	return model_bank_with(cur, p, old[:], status, src, allocator)
}

// The catalog right after `p` moved to another account: that account's last list, or none yet. For
// Claude, whose account changes with the chat, the list there was stays up until then.
models_bank_switched :: proc(cur: ^Model_Bank, p: Agent_Provider, account: u64, saved: ^Model_Bank, allocator := context.allocator) -> ^Model_Bank {
	list := make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	if saved != nil && saved.status[p] == .Ok {
		model_bank_entries(saved, p, &list)
		if p == .Claude do models_add_names(cur, p, &list)
		return model_bank_with(cur, p, list[:], .Ok, {saved.src[p].fetched_at, account, saved.src[p].cli}, allocator)
	}
	model_bank_entries(cur, p, &list)
	if p == .Claude && cur.status[p] == .Ok do return model_bank_with(cur, p, list[:], .Ok, {0, account, 0}, allocator)
	for &e in list do e.listed = false
	return model_bank_with(cur, p, list[:], .Unknown, {0, account, 0}, allocator)
}

// ── On disk ─────────────────────────────────────────────────────────────────

@(private = "file") g_model_save: struct {text: string, running, again: bool} // main thread; the job reads text

// Writes the catalog in the background. Asked for while one is being written, it writes once more.
models_cache_save :: proc() {
	when ODIN_TEST {
		return
	}
	if g_model_save.running {
		g_model_save.again = true
		return
	}
	g_model_save.running = true
	g_model_save.text = models_cache_encode(models_bank(), runtime.heap_allocator())
	diri_os_dispatch_async_bg(model_save_work, model_save_done, nil)
}

@(private = "file")
model_save_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	model_write_file(models_cache_path(), g_model_save.text)
}

@(private = "file")
model_save_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	delete(g_model_save.text, runtime.heap_allocator())
	again := g_model_save.again
	g_model_save = {}
	if again do models_cache_save()
}

@(private = "file")
model_write_file :: proc(path, text: string) {
	_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(text), i32(len(text)))
}

@(private = "file")
models_lists_dir :: proc() -> string {
	return fmt.tprintf("%s/model-lists", diri_ensure_data_dir())
}

// Keeps `p`'s list for when its account is used again: the cache file's format, with one provider.
models_list_keep :: proc(b: ^Model_Bank, p: Agent_Provider) {
	if b.src[p].account == 0 do return
	dir := models_lists_dir()
	if !os.exists(dir) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	list := make([dynamic]Model_Entry, 0, 32, context.temp_allocator)
	model_bank_entries(b, p, &list)
	one := model_bank_with(&Model_Bank{}, p, list[:], b.status[p], b.src[p], context.temp_allocator)
	name := fmt.tprintf("%s-%x.json", provider_name(p), b.src[p].account)
	model_write_file(fmt.tprintf("%s/%s", dir, name), models_cache_encode(one, context.temp_allocator))

	files, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	prefix := fmt.tprintf("%s-", provider_name(p))
	for {
		n, oldest := 0, -1
		for f, i in files {
			if !strings.has_prefix(f.name, prefix) || !strings.has_suffix(f.name, ".json") do continue
			n += 1
			if f.name != name && (oldest < 0 || time.diff(f.modification_time, files[oldest].modification_time) > 0) do oldest = i
		}
		if n <= MODEL_LISTS_KEPT || oldest < 0 do return
		_ = os.remove(fmt.tprintf("%s/%s", dir, files[oldest].name))
		files[oldest].name = ""
	}
}

models_list_kept :: proc(p: Agent_Provider, account: u64) -> ^Model_Bank {
	text := model_read_file(fmt.tprintf("%s/%s-%x.json", models_lists_dir(), provider_name(p), account), 4 << 20)
	if len(text) == 0 do return nil
	b, ok := models_cache_decode(text, context.temp_allocator)
	return ok && b.src[p].account == account ? b : nil
}

// ── Agents with models of their own ─────────────────────────────────────────

// opencode and Pi list models inside their agent (acp_models.odin), so each is asked on its own too.
@(private = "file")
Model_Extra :: struct {
	agent, model: string,
	running, ask: bool,
	tried:        i64,
}
@(private = "file") g_model_extras := [2]Model_Extra{{agent = "opencode", model = "acp:opencode"}, {agent = "pi", model = "acp:pi"}}

@(private = "file")
model_extra_maybe :: proc(x: ^Model_Extra, force: bool, now: i64) {
	if x.running do return
	missing := model_index_by_id(x.model) >= 0 && acp_models_needs_refresh(x.agent)
	if !force && now - x.tried < (missing ? i64(MODEL_RETRY_SECS) : i64(MODEL_CACHE_TTL_SECS)) do return
	x.running, x.ask, x.tried = true, force || missing, now
	diri_os_dispatch_async_bg(model_extra_work, model_extra_done, x)
}

@(private = "file")
model_extra_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	x := (^Model_Extra)(ctx)
	m, has := acp_manifest_by_id(x.agent)
	if !has do return
	if !x.ask { // an earlier launch may have asked within the hour
		fi, err := os.stat(acp_models_path(x.agent), context.temp_allocator)
		if err == nil && time.since(fi.modification_time) < MODEL_CACHE_TTL_SECS * time.Second do return
	}
	bin := acp_find_agent_bin(m, acp_search_dirs())
	if len(bin) == 0 do return
	if x.agent == "pi" {
		pi_models_probe(bin) // pi_driver.odin
		return
	}
	def_model := opencode_config_default_model(os.get_env("HOME", context.temp_allocator))
	if text, ok := models_run_capture({bin, "models", "--verbose"}, "", diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT); ok && len(text) > 0 {
		acp_models_keep_opencode_verbose(m.id, text, def_model)
	} else if text2, ok2 := models_run_capture({bin, "models"}, "", diri_ensure_data_dir(), filepath.dir(bin), MODEL_PROBE_TIMEOUT); ok2 {
		acp_models_keep_lines(m.id, text2)
	}
}

@(private = "file")
model_extra_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	(^Model_Extra)(ctx).running = false
	diri_os_request_render()
}

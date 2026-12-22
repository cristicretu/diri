package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Claude Code's newer features: claude_cli.odin, ultrareview.odin, claude_memory.odin, "More models".

@(private = "file")
cp_scratch :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/../build/test-homes/claude-parity-%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(dir)
	wl_mkdir_all(dir)
	return dir
}

@(private = "file")
cp_write :: proc(path, text: string) {
	i := strings.last_index_byte(path, '/')
	wl_mkdir_all(path[:i])
	_ = os.write_entire_file(path, transmute([]u8)text)
}

@(private = "file")
cp_args :: proc(argv: []cstring) -> []string {
	out := make([dynamic]string, 0, len(argv), context.temp_allocator)
	for a in argv do if a != nil do append(&out, string(a))
	return out[:]
}

@(private = "file")
cp_count :: proc(args: []string, what: string) -> (n: int, at: int) {
	at = -1
	for a, i in args do if a == what {
		n += 1
		at = i
	}
	return
}

@(private = "file")
cp_json :: proc(t: ^testing.T, text: string, loc := #caller_location) -> json.Object {
	v, err := json.parse_string(text, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "valid JSON", loc = loc)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
cp_at :: proc(o: json.Object, path: ..string) -> json.Value {
	o := o
	for k, i in path {
		if i == len(path) - 1 do return o[k]
		o, _ = o[k].(json.Object)
	}
	return nil
}

// The value at `path`, written out: "Concise", "true".
@(private = "file")
cp_is :: proc(o: json.Object, want: any, path: ..string) -> bool {
	v := cp_at(o, ..path)
	return v != nil && fmt.tprint(v) == fmt.tprint(want)
}

@(test)
test_claude_version :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for s in ([?]string{"2.1.353", " 2.1.353 (Claude Code)\n", "2.1.353@sha512"}) {
		v, ok := claude_version_parse(s)
		testing.expectf(t, ok && v == {2, 1, 353}, "%q", s)
	}
	for s in ([?]string{"", "2", "2.1", "2.1.x", "v2.1.3", "2.1.3.4", "2.1.9999999", "2.1.3beta"}) {
		_, ok := claude_version_parse(s)
		testing.expectf(t, !ok, "%q isn't one", s)
	}
	testing.expect(t, claude_version_has({2, 1, 341}, CLAUDE_HAS_ACCOUNT_SWITCH) && claude_version_has({2, 2, 0}, CLAUDE_HAS_ACCOUNT_SWITCH) && claude_version_has({3, 0, 0}, CLAUDE_HAS_ACCOUNT_SWITCH))
	testing.expect(t, !claude_version_has({2, 1, 340}, CLAUDE_HAS_ACCOUNT_SWITCH) && !claude_version_has({1, 9, 999}, CLAUDE_HAS_ACCOUNT_SWITCH))
	testing.expect(t, !claude_version_has({}, CLAUDE_HAS_SUBAGENT_TEXT), "not known: none of the newer flags")

	In :: struct {path: string, v: Claude_Version, ok: bool}
	for c in ([?]In{
		{"/Users/a/.local/share/claude/versions/2.1.353", {2, 1, 353}, true},
		{"/opt/homebrew/Caskroom/claude-code/2.1.300/claude", {2, 1, 300}, true},
		{`C:\Users\a\.local\share\claude\versions\2.1.353\claude.exe`, {2, 1, 353}, true},
		{"/Users/a/.local/share/mise/installs/node/22.1.0/bin/claude", {}, false}, // Node's
		{"/usr/local/bin/claude", {}, false},
	}) {
		v, ok := claude_version_in_path(c.path)
		testing.expectf(t, ok == c.ok && v == c.v, "%s: %v", c.path, v)
	}
}

@(test)
test_claude_version_of_install :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cp_scratch("version")
	defer wl_remove_tree(dir)
	defer claude_facts_set_test({})

	// npm: the package next to the program says it.
	pkg := fmt.tprintf("%s/lib/node_modules/@anthropic-ai/claude-code", dir)
	cp_write(fmt.tprintf("%s/package.json", pkg), `{"name":"@anthropic-ai/claude-code","version":"2.1.250"}`)
	cp_write(fmt.tprintf("%s/cli.js", pkg), "")
	testing.expect_value(t, claude_version_of(fmt.tprintf("%s/cli.js", pkg)), Claude_Version{2, 1, 250})
	// Another package's number isn't Claude's.
	cp_write(fmt.tprintf("%s/other/package.json", dir), `{"name":"wrapper","version":"9.9.9"}`)
	bin := fmt.tprintf("%s/other/claude", dir)
	cp_write(bin, "#!/bin/sh\n")
	testing.expect_value(t, claude_version_of(bin), Claude_Version{})
	// What that build said when it was last asked, until it is another build.
	claude_facts_set_test({cli = models_cli_key(bin), version = "2.1.260"})
	testing.expect_value(t, claude_version_of(bin), Claude_Version{2, 1, 260})
	cp_write(bin, "#!/bin/sh\n# updated\n")
	testing.expect_value(t, claude_version_of(bin), Claude_Version{})
	testing.expect_value(t, claude_version_of(""), Claude_Version{})
}

@(test)
test_claude_facts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	INIT :: `{"type":"system"}
{"type":"control_response","response":{"response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5"}],"output_style":"default","available_output_styles":["default","Proactive","My \"own\" style"],"claude_code_version":"2.1.353"}}}`
	f, ok := claude_facts_from_init(INIT, 0xfeed_beef_dead_cafe)
	testing.expect(t, ok && f.version == "2.1.353" && f.style == "default" && len(f.styles) == 3)
	g, ok2 := claude_facts_decode(claude_facts_encode(f))
	testing.expect(t, ok2 && g.cli == f.cli && g.version == f.version && g.style == f.style)
	if testing.expect_value(t, len(g.styles), 3) do testing.expect_value(t, g.styles[2], `My "own" style`)
	// An older Claude Code says less; a broken file says nothing.
	old, ok3 := claude_facts_from_init(`{"type":"control_response","response":{"response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus"}]}}}`, 1)
	testing.expect(t, ok3 && len(old.version) == 0 && len(old.styles) == 0)
	for s in ([?]string{"", "[]", "{"}) {
		_, bad := claude_facts_decode(s)
		testing.expectf(t, !bad, "%q", s)
	}
}

// Diri's settings and the person's own end up in the one --settings Claude reads; theirs win.
@(test)
test_claude_settings_merge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := cp_scratch("settings")
	defer wl_remove_tree(dir)
	cp_write(fmt.tprintf("%s/mine.json", dir), `{"outputStyle":"Learning","env":{"A":"1"},"sandbox":{"network":{"allowedDomains":["x.dev"]}},"n":12}`)

	one :: proc(t: ^testing.T, extra: []string, l: Claude_Launch, code: bool, loc := #caller_location) -> json.Object {
		args := claude_settings_args(extra, l, code)
		n, at := cp_count(args, "--settings")
		if !testing.expect(t, n == 1 && at + 1 < len(args), "one --settings", loc = loc) do return nil
		return cp_json(t, args[at + 1], loc)
	}
	strict := Claude_Launch{style = "Concise", sandbox = .Strict, cwd = dir}

	// Nothing to say: the arguments stay as they are.
	plain := []string{"--settings", "x.json", "--verbose"}
	testing.expect(t, raw_data(claude_settings_args(plain, {}, false)) == raw_data(plain))

	o := one(t, {"--verbose"}, strict, false)
	testing.expect(t, cp_is(o, "Concise", "outputStyle"))
	testing.expect(t, cp_is(o, true, "sandbox", "enabled"))
	testing.expect(t, cp_is(o, true, "sandbox", "failIfUnavailable"))
	testing.expect(t, cp_is(o, false, "sandbox", "allowUnsandboxedCommands"))
	o = one(t, nil, {sandbox = .On}, false)
	testing.expect(t, cp_at(o, "sandbox", "enabled") != nil && cp_at(o, "sandbox", "allowUnsandboxedCommands") == nil && cp_at(o, "outputStyle") == nil)

	// A file (relative to the chat's folder), JSON, and the = form; the last one counts, as for Claude.
	for extra in ([?][]string{
		{"--settings", "mine.json"},
		{"--settings", fmt.tprintf("%s/mine.json", dir)},
		{"--settings=mine.json"},
		{"--settings", `{"outputStyle":"Default"}`, "--settings", "mine.json"},
	}) {
		o = one(t, extra, strict, true)
		testing.expect(t, cp_is(o, "Learning", "outputStyle"), "theirs wins")
		testing.expect(t, cp_is(o, true, "sandbox", "enabled"), "and ours stays where they say nothing")
		testing.expect(t, cp_at(o, "sandbox", "network", "allowedDomains") != nil)
		testing.expect(t, cp_is(o, "1", "env", "A") && cp_at(o, "env", "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE") != nil)
	}
	testing.expect_value(t, len(claude_settings_args({"--settings", "mine.json", "--verbose"}, strict, false)), 3)

	// A file that can't be read: the sandbox isn't dropped for it, a style is.
	o = one(t, {"--settings", "gone.json"}, strict, false)
	testing.expect(t, cp_at(o, "sandbox", "enabled") != nil)
	kept := claude_settings_args({"--settings", "gone.json"}, {style = "Concise", cwd = dir}, false)
	testing.expect(t, len(kept) == 2 && kept[1] == "gone.json")
	kept = claude_settings_args({"--settings", fmt.tprintf("%s/mine.json", dir)}, {style = "Concise", cwd = dir, remote = true}, false)
	testing.expect(t, strings.has_suffix(kept[1], "/mine.json"), "a host's file isn't looked for here")
}

@(test)
test_claude_launch_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	spec := model_spec_by_id("claude-opus-5-5")
	argv :: proc(spec: Model_Spec, sid: string, cl: Claude_Launch) -> []string {
		a := build_provider_argv(spec, sid, "hi", context.temp_allocator, nil, nil, true, .Auto, false, cl)
		return cp_args(a[:])
	}
	all := Claude_Launch{style = "Concise", sandbox = .On, account_switch = true, subagent_text = true}
	a := argv(spec, "sid-1", all)
	n, at := cp_count(a, "--resume")
	testing.expect(t, n == 1 && a[at + 1] == "sid-1")
	n, _ = cp_count(a, "--allow-account-switch"); testing.expect_value(t, n, 1)
	n, _ = cp_count(a, "--forward-subagent-text"); testing.expect_value(t, n, 1)
	n, _ = cp_count(a, "--settings"); testing.expect_value(t, n, 1)
	// A new chat resumes nothing.
	n, _ = cp_count(argv(spec, "", all), "--allow-account-switch"); testing.expect_value(t, n, 0)
	// An older or unknown Claude Code, and other agents, get nothing new.
	for args in ([?][]string{argv(spec, "sid-1", {}), argv(model_spec_by_id("gpt-6.2-sol"), "sid-1", all)}) {
		for f in ([?]string{"--allow-account-switch", "--forward-subagent-text", "--settings"}) {
			n, _ = cp_count(args, f)
			testing.expectf(t, n == 0, "%s", f)
		}
	}
	// A host's Claude Code isn't this one: its version isn't known here.
	host := claude_launch_for("Concise", .Off, true, "/w", remote = true)
	testing.expect(t, !host.account_switch && !host.subagent_text && host.style == "Concise")
}

// Settings decide for a chat until Claude has started it; after that the chat keeps what it began with.
@(test)
test_claude_session_keeps_its_start :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	th: Store_Thread
	defer {delete(th.claude_style); delete(th.claude_sid)}
	agent_defaults_set_output_style("Concise")
	agent_defaults_set_sandbox(.Strict)
	claude_session_begin(&th)
	here := CLAUDE_HAS_SANDBOX ? Claude_Sandbox.Strict : .Off
	testing.expect(t, th.claude_style == "Concise" && th.claude_sandbox == here)
	th.claude_sid = strings.clone("sid-1")
	agent_defaults_set_output_style("")
	agent_defaults_set_sandbox(.Off)
	claude_session_begin(&th)
	testing.expect(t, th.claude_style == "Concise" && th.claude_sandbox == here)

	host := Store_Thread{host = "forge"}
	agent_defaults_set_sandbox(.On)
	claude_session_begin(&host)
	testing.expect_value(t, host.claude_sandbox, Claude_Sandbox.Off) // "local" is this computer

	// A standby process started with other settings isn't used.
	testing.expect_value(t, claude_launch_key("--verbose", "", .Off), "--verbose")
	testing.expect(t, claude_launch_key("", "Concise", .Off) != claude_launch_key("", "", .On) && claude_launch_key("", "", .On) != claude_launch_key("", "", .Strict))
	for s in Claude_Sandbox do testing.expect_value(t, claude_sandbox_parse(claude_sandbox_wire(s)), s)
	testing.expect_value(t, claude_sandbox_parse("something newer"), Claude_Sandbox.Strict)
}

@(test)
test_claude_defaults_saved :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	// Untouched, the file is what it was before these existed.
	none := agent_defaults_encode_test()
	testing.expect(t, !strings.contains(none, "output_style") && !strings.contains(none, "sandbox"))
	agent_defaults_set_output_style("Explanatory")
	agent_defaults_set_sandbox(.On)
	text := strings.clone(agent_defaults_encode_test(), context.temp_allocator)
	agent_defaults_reset_test()
	agent_defaults_decode_test(text)
	style, sandbox := agent_defaults_claude()
	testing.expect(t, style == "Explanatory" && sandbox == .On)
	// The daemon's op: only what is named changes.
	out := agent_defaults_daemon_handle_op("agent_defaults_set", cp_json(t, `{"agent":"claude","sandbox":"strict"}`))
	style, sandbox = agent_defaults_claude()
	testing.expect(t, style == "Explanatory" && sandbox == .Strict)
	testing.expect(t, strings.contains(out, `"output_style":"Explanatory"`) && strings.contains(out, `"sandbox":"strict"`))
	_ = agent_defaults_daemon_handle_op("agent_defaults_set", cp_json(t, `{"agent":"claude","output_style":"","sandbox":"off"}`))
	style, sandbox = agent_defaults_claude()
	testing.expect(t, style == "" && sandbox == .Off)
}

@(test)
test_claude_terminal_settings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	agent_defaults_set_output_style("Concise")
	agent_defaults_set_sandbox(.Strict)
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	base := [1]cstring{"claude"}
	args := cp_args(term_inject_argv(ts, .Claude, base[:]))
	n, at := cp_count(args, "--settings")
	if testing.expect_value(t, n, 1) {
		testing.expect(t, strings.contains(args[at + 1], "Concise"))
		testing.expect_value(t, strings.contains(args[at + 1], "sandbox"), CLAUDE_HAS_SANDBOX)
	}
	// Started again without Diri's extras: still in its sandbox.
	ts.inj.plain = true
	args = cp_args(term_inject_argv(ts, .Claude, base[:]))
	n, at = cp_count(args, "--settings")
	testing.expect_value(t, n, CLAUDE_HAS_SANDBOX ? 1 : 0)
	if n == 1 do testing.expect(t, strings.contains(args[at + 1], "sandbox") && !strings.contains(args[at + 1], "Concise"))
	// Codex has none of this.
	n, _ = cp_count(cp_args(term_inject_argv(ts, .Codex, base[:])), "--settings")
	testing.expect_value(t, n, 0)
}

@(test)
test_more_models_cache_and_rows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b := models_fixture_bank(context.temp_allocator)
	text := models_cache_encode(b, context.temp_allocator)
	// A Diri without "More models" reads `listed` and keeps leaving them out.
	testing.expect(t, strings.contains(text, `"listed":false,"more":true`))
	back, ok := models_cache_decode(text, context.temp_allocator)
	testing.expect(t, ok && back.listed == b.listed)
	cat := back.specs[:back.listed]
	extra := 0
	for m in cat do if m.more do extra += 1
	testing.expect_value(t, extra, 3)

	kinds :: proc(cat: []Model_Spec, rows: []Picker_Row) -> (models, more, toggles: int) {
		for r in rows do #partial switch r.kind {
		case .Model: if cat[r.mi].provider == .Claude do if cat[r.mi].more do more += 1; else do models += 1
		case .More:  toggles += 1
		}
		return
	}
	models, more, toggles := kinds(cat, picker_rows_for(cat, "", ""))
	testing.expect(t, models == 4 && more == 0 && toggles == 1)
	models, more, toggles = kinds(cat, picker_rows_for(cat, "", "", true))
	testing.expect(t, models == 4 && more == 3 && toggles == 1)
	// A search finds them without opening anything.
	rows := picker_rows_for(cat, "haiku 4.5", "")
	testing.expect(t, len(rows) > 0 && rows[0].kind == .Model && cat[rows[0].mi].more)
	// No extras, no row.
	few := make([dynamic]Model_Spec, 0, 8, context.temp_allocator)
	for m in cat do if !m.more do append(&few, m)
	_, _, toggles = kinds(few[:], picker_rows_for(few[:], "", ""))
	testing.expect_value(t, toggles, 0)
}

// ── /ultrareview ────────────────────────────────────────────────────────────

@(test)
test_ultrareview_line :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	L :: ultrareview_line
	testing.expect_value(t, L("", "", "", .Posix), "claude '/ultrareview'")
	testing.expect_value(t, L("1604", "", "", .Posix), "claude '/ultrareview 1604'")
	testing.expect_value(t, L("7", "/opt/my tools/claude", "/d/it's", .Posix), `env CLAUDE_SECURESTORAGE_CONFIG_DIR='/d/it'\''s' '/opt/my tools/claude' '/ultrareview 7'`)
	testing.expect_value(t, L("7", `C:\my tools\claude.exe`, `C:\it's`, .PowerShell), `$env:CLAUDE_SECURESTORAGE_CONFIG_DIR = 'C:\it''s'; & 'C:\my tools\claude.exe' '/ultrareview 7'`)
	// It is typed into a shell: nothing in it can end the quotes or press a key.
	testing.expect_value(t, L("1'; rm -rf ~; '", "", "", .Posix), `claude '/ultrareview 1'\''; rm -rf ~; '\'''`)
	bad := L("1\r\nls\x03\x1b[A\u0085", "", "", .Posix)
	for r in bad do testing.expect(t, r >= ' ' && !(r >= 0x7f && r < 0xa0), "no control characters")

	P :: struct {text, target: string, ok: bool}
	for c in ([?]P{
		{"/ultrareview", "", true}, {"  /ultrareview  ", "", true}, {"/ultrareview 12", "12", true}, {"/ultrareview\n12", "12", true},
		{"/ultrareviews", "", false}, {"/ultra", "", false}, {"run /ultrareview", "", false}, {"", "", false},
	}) {
		target, ok := ultrareview_parse(c.text)
		testing.expectf(t, ok == c.ok && target == c.target, "%q: %q %v", c.text, target, ok)
	}
}

@(test)
test_ultrareview_button :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := Diff_Git_Status{loaded = true, is_repo = true, branch = "feat/x", has_base = true, has_commits = true, has_claude = true}
	shown :: proc(s: Diff_Git_Status) -> bool {return diff_git_derive_actions(s).show_review}
	testing.expect(t, !shown(s), "nothing to review")
	for k in 0 ..< 3 {
		c := s
		switch k {
		case 0: c.ahead_base = 2
		case 1: c.dirty_count = 1
		case 2: c.has_open_pr = true
		}
		testing.expect(t, shown(c))
		c.has_claude = false
		testing.expect(t, !shown(c), "no Claude Code, no button")
	}
	// The pull request when it has everything; the branch while something is only here.
	s.has_open_pr, s.pr_number, s.ahead_base = true, 1604, 3
	testing.expect_value(t, ultrareview_target(s), "1604")
	s.ahead_upstream = 1
	testing.expect_value(t, ultrareview_target(s), "")
	s.ahead_upstream, s.dirty_count = 0, 2
	testing.expect_value(t, ultrareview_target(s), "")
}

// ── Memory ──────────────────────────────────────────────────────────────────

@(test)
test_claude_memory_folder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cfg := cp_scratch("memory")
	defer wl_remove_tree(cfg)
	// Every worktree of a repository has the main checkout's; outside git it's the folder's own.
	main := fmt.tprintf("%s/projects/-w-my-app/memory", cfg)
	testing.expect_value(t, claude_memory_dir(cfg, "/w/my.app/", "/w/my.app/.git"), main)
	testing.expect_value(t, claude_memory_dir(cfg, "/w/trees/fix-1", "/w/my.app/.git"), main)
	testing.expect_value(t, claude_memory_dir(cfg, "/w/notes", ""), fmt.tprintf("%s/projects/-w-notes/memory", cfg))
	testing.expect_value(t, claude_memory_dir(cfg, "", ""), "")

	testing.expect_value(t, claude_memory_first(main), "") // no folder
	wl_mkdir_all(main)
	testing.expect_value(t, claude_memory_first(main), "") // no notes
	cp_write(fmt.tprintf("%s/zeta.md", main), "z")
	cp_write(fmt.tprintf("%s/alpha.md", main), "a")
	cp_write(fmt.tprintf("%s/.lock", main), "")
	testing.expect_value(t, claude_memory_first(main), "alpha.md")
	cp_write(fmt.tprintf("%s/MEMORY.md", main), "m")
	testing.expect_value(t, claude_memory_first(main), "MEMORY.md")

	// A folder of the person's own choosing.
	cp_write(fmt.tprintf("%s/settings.json", cfg), `{"autoMemoryDirectory":"/w/my notes/"}`)
	testing.expect_value(t, claude_memory_dir(cfg, "/w/my.app", "/w/my.app/.git"), "/w/my notes")
	cp_write(fmt.tprintf("%s/settings.json", cfg), `not json`)
	testing.expect_value(t, claude_memory_dir(cfg, "/w/my.app", "/w/my.app/.git"), main)
}

// Both through the real app_frame: the popover's row opens the notes in the Files pane, the footer's
// button and the composer's command open Claude's review. DIRI_PARITY_PNG=<dir> writes the frames.
@(test)
test_claude_parity_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	// Outside this repository: a folder in one is a case of its own, below.
	tmp, _ := os.temp_directory(context.temp_allocator)
	home := fmt.aprintf("%s/diri-claude-parity-%d", strings.trim_right(tmp, "/"), os.get_pid())
	wl_remove_tree(home)
	defer {wl_remove_tree(home); delete(home)}
	wl_mkdir_all(fmt.tprintf("%s/.diri-odin", home))
	png, has_png := os.lookup_env("DIRI_PARITY_PNG", context.allocator)
	if has_png do wl_mkdir_all(png)
	g_sc.png = has_png ? png : ""
	defer {g_sc.png = ""; if has_png do delete(png)}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		g_app.beh.overlay_count = 0
		field_clear(&g_app.composer_field)
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.ws_inspect = {}
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	repo := fmt.aprintf("%s/parser", home) // app_frame clears the temp allocator
	defer delete(repo)
	cp_write(fmt.tprintf("%s/main.odin", repo), "package parser\n")
	notes := fmt.aprintf("%s/.claude/projects/%s/memory", home, dup_claude_project_dir(repo))
	defer delete(notes)
	cp_write(fmt.tprintf("%s/MEMORY.md", notes), "# Memory\n\n- [Release steps](release.md): tag from main, then the notes\n- [Test database](test-db.md): reset it before the login tests\n")
	cp_write(fmt.tprintf("%s/release.md", notes), "Tag from main.\n")
	cp_write(fmt.tprintf("%s/test-db.md", notes), "Reset first.\n")
	g_sc.talk = true
	defer g_sc.talk = false
	if !sc_reset(t, home) do return
	sc_settle()

	// 1. The popover.
	wi := &g_app.ws_inspect
	look :: proc(repo: string) {
		wi := &g_app.ws_inspect
		ws_set(wi.cwd_buf[:], &wi.cwd_len, repo)
		wi.editor_label_len = copy(wi.editor_label_buf[:], "Open in Zed")
		wi.editor_id_len = copy(wi.editor_id_buf[:], "zed")
		claude_memory_inspect_bg(repo, "", wi)
	}
	look(repo)
	testing.expect_value(t, string(wi.memory_note_buf[:wi.memory_note_len]), "MEMORY.md")
	p := ws_pop_build(&g_app, 0, 0, 0, 0)
	testing.expect(t, p.plan.memory && p.memory_r.y > p.files_r.y)
	wi.memory_len = 0
	testing.expect_value(t, ws_pop_build(&g_app, 0, 0, 0, 0).memory_r, Rect{}) // no notes, no row
	look(repo)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_WORKSPACE_POPOVER, kind = .Popover, bounds = Rect{0, 0, 2000, 2000}})
	for _ in 0 ..< 20 {look(repo); sc_frame()}
	sc_shot("01-popover-dark")
	g_app.dark_mode = false
	for _ in 0 ..< 20 {look(repo); sc_frame()}
	sc_shot("01-popover-light")
	g_app.dark_mode = true
	g_app.beh.overlay_count = 0
	testing.expect(t, claude_memory_open(&g_app))
	sc_settle()
	testing.expect_value(t, diff_view_cwd(), notes)
	testing.expect_value(t, g_dv.mode, Diff_Mode.Files)
	shows :: proc(t: ^testing.T, loc := #caller_location) {
		d := g_fv.doc
		testing.expect(t, d != nil && d.kind == .Text && !d.read_only && strings.has_suffix(d.path, "/MEMORY.md"), "the note shows, and can be edited", loc = loc)
	}
	shows(t)
	fv_index_load_now(notes)
	sc_settle()
	shows(t)
	sc_shot("02-memory-open-dark")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("02-memory-open-light")
	g_app.dark_mode = true

	// Dotfiles: the folder is inside a repository, which its files are then named from.
	if _, ok := cp_git(home, {"init", "-q", "-b", "main"}); ok {
		for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "s-a" do select_agent(&g_app, ai)
		look(repo)
		testing.expect(t, claude_memory_open(&g_app))
		shows(t)
		fv_index_load_now(diff_view_cwd())
		sc_settle(5)
		shows(t)
	}

	// 2. The footer of the Changes pane.
	h := runtime.heap_allocator()
	diff_git_status_free(&g_dga.status)
	ws_set(g_dga.cwd[:], &g_dga.cwd_len, repo)
	g_dga.status = Diff_Git_Status{
		loaded = true, is_repo = true, branch = strings.clone("fix/login-race", h), upstream = strings.clone("origin/fix/login-race", h),
		has_remote = true, has_base = true, has_commits = true, ahead_base = 3, has_gh = true, has_claude = true,
		has_open_pr = true, pr_number = 1604, pr_url = strings.clone("https://github.com/acme/parser/pull/1604", h),
	}
	quads := make([]Quad, 4096, context.temp_allocator)
	ime: [4]f32
	th := theme_build(.Neutral, false, false)
	footer :: proc(quads: []Quad, th: ^Theme, w: f32, ime: ^[4]f32) {
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, w, 60}}
		_ = diff_git_draw_bar(&dl, th, &g_app, Rect{0, 0, w, DIFF_GIT_BAR_H}, "", -1, -1, false, false, ime)
	}
	footer(quads, &th, 620, &ime)
	r := g_dga.review_r
	if testing.expect(t, r.w > 0 && r.x + r.w < g_dga.pr_link_r.x, "beside the pull request") {
		testing.expect(t, diff_git_mouse_down(repo, "", r.x + 5, r.y + 5))
		testing.expect_value(t, g_ultrareview_test, strings.concatenate({repo, "|claude '/ultrareview 1604'"}, context.temp_allocator))
	}
	footer(quads, &th, 150, &ime)
	testing.expect(t, g_dga.review_r.w == 0 && g_dga.pr_link_r.w > 0, "a narrow pane keeps the pull request")

	// 3. The command in the composer.
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "s-a" do select_agent(&g_app, ai)
	sc_settle(5)
	_ = field_append_text(&g_app.composer_field, "/ultrareview 12", false)
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	testing.expect_value(t, g_ultrareview_test, strings.concatenate({home, "|claude '/ultrareview 12'"}, context.temp_allocator))
	testing.expect_value(t, g_app.composer_field.len, 0)
	delete(g_ultrareview_test)
	g_ultrareview_test = ""
}

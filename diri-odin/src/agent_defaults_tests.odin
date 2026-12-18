package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Tests for per-agent defaults, CLI-default model inheritance, per-schedule reasoning effort,
// optional extra CLI launch arguments, MCP/CLI parity, and Settings › General › Agents +
// Schedule editor rendered UI.

@(test)
test_agent_defaults_cli_inheritance_and_extra_args :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	has_pair :: proc(argv: []cstring, a, b: string) -> bool {
		for i in 0 ..< len(argv) - 1 {
			if argv[i] != nil && argv[i + 1] != nil && string(argv[i]) == a && string(argv[i + 1]) == b do return true
		}
		return false
	}
	has_flag :: proc(argv: []cstring, a: string) -> bool {
		for x in argv do if x != nil && string(x) == a do return true
		return false
	}

	// 1. CLI default sentinel omits --model / -m when Settings default_model is unset.
	cl_def := model_resolve_for_launch(model_spec_by_id(CLAUDE_DEFAULT_MODEL_ID))
	testing.expect_value(t, cl_def.id, CLAUDE_DEFAULT_MODEL_ID)
	cl_argv := build_provider_argv(cl_def, "", "hi")
	testing.expect(t, !has_flag(cl_argv[:], "--model"), "Claude CLI default omits --model")
	testing.expect(t, !has_flag(cl_argv[:], "--effort"), "Claude Default effort omits --effort")

	cx_def := model_resolve_for_launch(model_spec_by_id(CODEX_DEFAULT_MODEL_ID))
	cx_argv := build_provider_argv(cx_def, "", "hi")
	testing.expect(t, !has_flag(cx_argv[:], "-m"), "Codex CLI default omits -m")

	gm_def := model_resolve_for_launch(model_spec_by_id(GEMINI_DEFAULT_MODEL_ID))
	gm_argv := build_provider_argv(gm_def, "", "hi")
	testing.expect(t, !has_flag(gm_argv[:], "--model"), "Gemini CLI default omits --model")

	// 2. Setting a default_model in agent defaults resolves `<agent>:default` and `@claude`.
	agent_defaults_set_model(.Claude, "claude-opus-5-5")
	cl_res := model_resolve_for_launch(Model_Spec{id = CLAUDE_DEFAULT_MODEL_ID, provider = .Claude, effort = .High})
	testing.expect_value(t, cl_res.id, "claude-opus-5-5")
	cl_argv2 := build_provider_argv(cl_res, "", "hi")
	testing.expect(t, has_pair(cl_argv2[:], "--model", "claude-opus-5-5"), "resolved default model passed")
	if m, ok := mention_resolve_model("@claude"); testing.expect(t, ok) {
		testing.expect_value(t, m.id, "claude-opus-5-5")
	}

	// Clearing back to CLI default restores inheritance.
	agent_defaults_set_model(.Claude, "default")
	testing.expect_value(t, agent_defaults_model(.Claude), "")
	cl_res2 := model_resolve_for_launch(model_spec_by_id(CLAUDE_DEFAULT_MODEL_ID))
	testing.expect_value(t, cl_res2.id, CLAUDE_DEFAULT_MODEL_ID)

	// 3. Extra CLI args: quoting round-trip + merge order (agent default then session override).
	joined := command_join_quoted({"--max-turns", "5", "--system-prompt", "hello world"})
	parts := command_split(joined)
	testing.expect_value(t, len(parts), 4)
	if len(parts) == 4 {
		testing.expect_value(t, parts[0], "--max-turns")
		testing.expect_value(t, parts[1], "5")
		testing.expect_value(t, parts[2], "--system-prompt")
		testing.expect_value(t, parts[3], "hello world")
	}

	agent_defaults_set_extra_args(.Claude, "--max-turns 10")
	merged := make([dynamic]string, 0, 8, context.temp_allocator)
	agent_extra_args_append(&merged, .Claude, `--append-system-prompt "be brief"`)
	testing.expect_value(t, len(merged), 4)
	cl_argv3 := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "hi", extra_args = merged[:])
	testing.expect(t, has_pair(cl_argv3[:], "--max-turns", "10"))
	testing.expect(t, has_pair(cl_argv3[:], "--append-system-prompt", "be brief"))

	// Gemini ACP argv receives user extra args too.
	gacp := gemini_acp_argv(nil, .Auto_Edit, {"--verbose", "--flag", "x"})
	testing.expect(t, has_flag(gacp[:], "--verbose"))
	testing.expect(t, has_pair(gacp[:], "--flag", "x"))

	// 4. live_same_agent forces a fresh Claude process when returning to Default effort or CLI-default model.
	opus_hi := Model_Spec{id = "claude-opus-5-5", provider = .Claude, effort = .High}
	opus_def := Model_Spec{id = "claude-opus-5-5", provider = .Claude, effort = .Default}
	testing.expect(t, !live_same_agent(.Claude_Stdin, opus_hi, opus_def, false), "returning to Default effort restarts Claude")
	testing.expect(t, !live_same_agent(.Claude_Stdin, opus_def, cl_def, false), "switching to CLI default model restarts Claude")
}

@(test)
test_schedule_effort_and_extra_args_roundtrip_and_fire :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	dir := fmt.tprintf("%s/../build/test-homes/sched-effort-%d", #directory, os.get_pid())
	wl_remove_tree(dir)
	_ = os.make_directory_all(dir)
	defer wl_remove_tree(dir)

	d: Daemon
	defer {
		sched_engine_destroy(&d.schedules)
		store_state_destroy(&d.state)
	}
	d.schedules.path = strings.clone(fmt.tprintf("%s/%s", dir, SCHED_FILE))
	d.schedules.no_fsync = true
	d.schedules.now_override = 1_770_000_000
	d.schedules.zone = SCHED_LOCAL_ZONE

	fired_eff := Effort_Level.Default
	fired_extra := ""
	@(static) g_cap_eff: Effort_Level
	@(static) g_cap_extra: [128]u8
	@(static) g_cap_extra_len: int
	g_cap_eff = .Default
	g_cap_extra_len = 0
	d.schedules.launch_hook = proc(d: ^Daemon, tidx: int, s: ^Schedule) {
		g_cap_eff = s.effort
		g_cap_extra_len = copy(g_cap_extra[:], d.state.threads[tidx].extra_args)
	}

	srv := Mcp_Server{direct_daemon = &d}

	// Schedule A: fast model, low effort, string extra_args
	a_args_val, _ := json.parse_string(`{"name":"Fast check","prompt":"Check CI","when":"every day at 9:00","model_id":"claude-haiku-4-5-20251001","effort":"low","extra_args":"--max-turns 3"}`, allocator = context.temp_allocator)
	a_res, a_err := mcp_tool_schedule_agent(&srv, a_args_val.(json.Object), context.temp_allocator)
	testing.expect(t, !a_err, a_res)
	testing.expect(t, strings.contains(a_res, `"effort":"low"`))
	testing.expect(t, strings.contains(a_res, `"extra_args":"--max-turns 3"`))

	// Schedule B: Opus, max effort, array extra_args
	b_args_val, _ := json.parse_string(`{"name":"Deep review","prompt":"Review architecture","when":"every weekday at 10:00","model_id":"claude-opus-5-5","effort":"max","extra_args":["--max-turns","20","--append-system-prompt","thorough review"]}`, allocator = context.temp_allocator)
	b_res, b_err := mcp_tool_schedule_agent(&srv, b_args_val.(json.Object), context.temp_allocator)
	testing.expect(t, !b_err, b_res)
	testing.expect(t, strings.contains(b_res, `"effort":"max"`))

	// Invalid effort is rejected cleanly.
	bad_val, _ := json.parse_string(`{"prompt":"Bad","when":"every day at 9:00","effort":"turbo"}`, allocator = context.temp_allocator)
	_, bad_err := mcp_tool_schedule_agent(&srv, bad_val.(json.Object), context.temp_allocator)
	testing.expect(t, bad_err, "unknown effort rejected")

	// Verify both schedules retain independent configuration.
	testing.expect_value(t, len(d.schedules.list), 2)
	if len(d.schedules.list) == 2 {
		testing.expect_value(t, d.schedules.list[0].effort, Effort_Level.Low)
		testing.expect_value(t, d.schedules.list[0].extra_args, "--max-turns 3")
		testing.expect_value(t, d.schedules.list[1].effort, Effort_Level.Max)
		testing.expect_value(t, d.schedules.list[1].extra_args, `--max-turns 20 --append-system-prompt "thorough review"`)

		// Firing schedule B passes its effort & extra_args to the run thread.
		_ = sched_fire(&d, 1, d.schedules.now_override, d.schedules.now_override, .Manual, 0)
		fired_eff = g_cap_eff
		fired_extra = string(g_cap_extra[:g_cap_extra_len])
		testing.expect_value(t, fired_eff, Effort_Level.Max)
		testing.expect_value(t, fired_extra, `--max-turns 20 --append-system-prompt "thorough review"`)

		// Editing prompt alone preserves effort and extra_args.
		bid := d.schedules.list[1].id
		ed1_val, _ := json.parse_string(fmt.tprintf(`{{"schedule_id":"%s","prompt":"Review architecture v2"}}`, bid), allocator = context.temp_allocator)
		_, ed1_err := mcp_tool_schedule_agent(&srv, ed1_val.(json.Object), context.temp_allocator)
		testing.expect(t, !ed1_err)
		testing.expect_value(t, d.schedules.list[1].effort, Effort_Level.Max)
		testing.expect_value(t, d.schedules.list[1].extra_args, `--max-turns 20 --append-system-prompt "thorough review"`)

		// Explicitly passing effort:"default" and extra_args:"" clears both.
		ed2_val, _ := json.parse_string(fmt.tprintf(`{{"schedule_id":"%s","effort":"default","extra_args":""}}`, bid), allocator = context.temp_allocator)
		_, ed2_err := mcp_tool_schedule_agent(&srv, ed2_val.(json.Object), context.temp_allocator)
		testing.expect(t, !ed2_err)
		testing.expect_value(t, d.schedules.list[1].effort, Effort_Level.Default)
		testing.expect_value(t, d.schedules.list[1].extra_args, "")
	}

	// Journal replay preserves effort & extra_args on schedule A.
	e2: Sched_Engine
	defer sched_engine_destroy(&e2)
	e2.path = strings.clone(fmt.tprintf("%s/%s", dir, SCHED_FILE))
	e2.zone = SCHED_LOCAL_ZONE
	sched_load(&e2, e2.path)
	testing.expect_value(t, len(e2.list), 2)
	if len(e2.list) == 2 {
		testing.expect_value(t, e2.list[0].effort, Effort_Level.Low)
		testing.expect_value(t, e2.list[0].extra_args, "--max-turns 3")
		testing.expect_value(t, e2.list[1].effort, Effort_Level.Default)
		testing.expect_value(t, e2.list[1].extra_args, "")
	}

	// MCP diri_agent_defaults + CLI agent_defaults_cli_run & schedule_cli_run.
	cli_out, cli_err := agent_defaults_cli_run({"--agent", "codex", "--model", "gpt-6.2-sol", "--effort", "xhigh", "--extra-args", "--full-auto"}, &d)
	testing.expect(t, !cli_err, cli_out)
	testing.expect(t, strings.contains(cli_out, `"default_model":"gpt-6.2-sol"`))
	testing.expect(t, strings.contains(cli_out, `"effort":"xhigh"`))
	testing.expect(t, strings.contains(cli_out, `"extra_args":"--full-auto"`))

	scli_out, scli_err := schedule_cli_run({"--list"}, &d)
	testing.expect(t, !scli_err, scli_out)
	testing.expect(t, strings.contains(scli_out, `"effort":"low"`))
	testing.expect(t, strings.contains(scli_out, `"extra_args":"--max-turns 3"`))
}

@(test)
test_term_inject_applies_agent_defaults_and_overrides :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	has_pair :: proc(argv: []cstring, a, b: string) -> bool {
		for i in 0 ..< len(argv) - 1 {
			if argv[i] != nil && argv[i + 1] != nil && string(argv[i]) == a && string(argv[i + 1]) == b do return true
		}
		return false
	}

	agent_defaults_set_model(.Claude, "claude-opus-5-5")
	agent_defaults_set_extra_args(.Claude, "--max-turns 8")

	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	term_inject_set_launch_opts(ts, "", .High, "--verbose")
	base := [1]cstring{cstring("claude")}
	argv := term_inject_argv(ts, .Claude, base[:])
	testing.expect(t, has_pair(argv, "--model", "claude-opus-5-5"))
	testing.expect(t, has_pair(argv, "--effort", "high"))
	testing.expect(t, has_pair(argv, "--max-turns", "8"))
	found_verbose := false
	for a in argv do if a != nil && string(a) == "--verbose" do found_verbose = true
	testing.expect(t, found_verbose, "per-session extra arg appended")
}

// Headless Metal UI verification for Settings › General › Agents, Schedule editor Intelligence
// slider & Arguments field, and Schedule Detail page.
// DIRI_AGENT_DEFAULTS_PNG=<dir> writes PNG screenshots for visual inspection.
@(test)
test_agent_defaults_and_sched_effort_ui_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	home := fmt.aprintf("%s/../build/test-homes/agent-defaults-ui-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_AGENT_DEFAULTS_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_set_gen.sub = .None
		g_app.settings_tab = .General
		g_sched_ui.page = .None
		g_sched_ed.open, g_sched_ed.pop = false, .None
		g_app.dark_mode = true
		effort_select(.Claude, .Default)
		effort_select(.Codex, .Default)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	// Opening the model picker re-detects ACP agents and can publish a new model bank; put the
	// fixture bank back so tests that read it afterwards (effort_tests.odin) see the fixtures.
	saved_bank := models_bank_published()
	defer models_bank_publish(saved_bank)
	cat := model_catalog_slice()
	saved_eff := make([]Effort_Set, len(cat), context.temp_allocator)
	for &m, i in cat {
		saved_eff[i] = m.efforts
		if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
		if m.provider == .Codex do m.efforts = {.Low, .Medium, .High, .XHigh}
	}
	defer for &m, i in model_catalog_slice() do if i < len(saved_eff) do m.efforts = saved_eff[i]

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F, n := 30) {for _ in 0 ..< n do _ = frame(f)}
	click :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(f, 8)
	}
	shot :: proc(f: ^F, png: string, has_png: bool, name: string) {
		if !has_png do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", png, name), f.qc, f.w, f.h, &bg[0])
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true

	// 1. Settings › General › Agents (dark & light)
	agent_defaults_set_model(.Claude, "claude-opus-5-5")
	agent_defaults_set_binary_path(.Claude, "~/.local/bin/claude")
	agent_defaults_set_extra_args(.Claude, "--max-turns 12")
	agent_defaults_set_env_vars(.Claude, "ANTHROPIC_BASE_URL=https://proxy.internal")
	agent_defaults_set_enabled(.Gemini, false)
	agent_diag_set_test(.Claude, Agent_Diag{state = .Ready, path = "/Users/dev/.local/bin/claude", version = "2.1.48 (Claude Code)", custom = true})
	agent_diag_set_test(.Codex, Agent_Diag{state = .Ready, path = "/opt/homebrew/bin/codex", version = "codex-cli 0.42.0"})
	effort_select(.Claude, .High)
	effort_select(.Codex, .Medium)
	claude_facts_set_test({cli = 1, version = "2.1.353", style = "default", styles = {"default", "Proactive", "Concise", "Explanatory", "Learning"}})
	defer claude_facts_set_test({})

	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .General
	settings_open_sub(&g_app, .Agents)
	settle(&f)
	testing.expect_value(t, g_set_gen.sub, Settings_Sub.Agents)
	shot(&f, png, has_png, "01-settings-agents-dark")

	// Open Claude's Default model dropdown to show CLI default + discovered models.
	set_g := compute_settings_geom(&g_app, f.w, f.h)
	px := set_g.pane_r.x + 28
	pw := max(260.0, set_g.pane_r.w - 56)
	ctl_w := min(f32(256), pw * 0.56)
	row_base := settings_rows_y(&g_app, set_g.pane_r)
	click(&f, px + pw - ctl_w * 0.5, row_base + 50 + 17)
	settle(&f, 10)
	shot(&f, png, has_png, "01b-settings-agents-menu")
	_ = frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f, 6)

	// Claude's output style and sandbox: chosen here, for sessions from now on.
	pick_style := g_adui.style_r
	click(&f, pick_style.x + pick_style.w * 0.5, pick_style.y + pick_style.h * 0.5)
	settle(&f, 10)
	testing.expect_value(t, g_adui.opt_n, 5) // its own "default" is what "CLI default" already is
	shot(&f, png, has_png, "01d-settings-output-style-menu")
	click(&f, g_adui.opt_r[2].x + 40, g_adui.opt_r[2].y + 10)
	{
		style, sandbox := agent_defaults_claude()
		testing.expect_value(t, style, "Concise")
		testing.expect_value(t, sandbox, Claude_Sandbox.Off)
	}
	when CLAUDE_HAS_SANDBOX {
		sandbox_is :: proc() -> Claude_Sandbox {
			_, s := agent_defaults_claude()
			return s
		}
		testing.expect_value(t, g_adui.strict_r, Rect{}) // nothing to be strict about yet
		click(&f, g_adui.sandbox_r.x + 10, g_adui.sandbox_r.y + 10)
		testing.expect_value(t, sandbox_is(), Claude_Sandbox.On)
		click(&f, g_adui.strict_r.x + 10, g_adui.strict_r.y + 10)
		testing.expect_value(t, sandbox_is(), Claude_Sandbox.Strict)
		shot(&f, png, has_png, "01e-settings-sandbox-strict")
		click(&f, g_adui.strict_r.x + 10, g_adui.strict_r.y + 10)
		testing.expect_value(t, sandbox_is(), Claude_Sandbox.On)
		click(&f, g_adui.strict_r.x + 10, g_adui.strict_r.y + 10)
		click(&f, g_adui.sandbox_r.x + 10, g_adui.sandbox_r.y + 10)
		testing.expect_value(t, sandbox_is(), Claude_Sandbox.Off)
	}

	// The text boxes take ⌘A ⌘C ⌘V ⌘X ⌘Z, and each change is saved (#1488).
	{
		sync.mutex_lock(&g_clip_test_mu)
		defer sync.mutex_unlock(&g_clip_test_mu)
		diri_os_clipboard_use_private(true)
		defer diri_os_clipboard_use_private(false)
		press :: proc(f: ^F, key: Key_Code, mods := MOD_CMD) {_ = frame(f, Event{kind = .Key_Down, key = key, mods = mods})}
		clip_is :: proc(want: string) -> bool {
			buf: [256]u8
			n := int(diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf))))
			return string(buf[:max(n, 0)]) == want
		}
		br := g_adui.field_r[0] // Claude's command path
		click(&f, br.x + br.w * 0.5, br.y + br.h * 0.5)
		press(&f, .A)
		press(&f, .C)
		testing.expect(t, clip_is("~/.local/bin/claude"), "⌘C copies the path")
		pasted := "/opt/tools/bin/claude\n" // as copied from a terminal, with its line end
		diri_os_clipboard_set(raw_data(pasted), i32(len(pasted)))
		press(&f, .V)
		testing.expect_value(t, agent_defaults_binary_path(.Claude), "/opt/tools/bin/claude")
		settle(&f, 4)
		shot(&f, png, has_png, "01c-settings-agents-pasted")
		press(&f, .Z)
		testing.expect_value(t, agent_defaults_binary_path(.Claude), "~/.local/bin/claude")
		press(&f, .Z, MOD_CMD | MOD_SHIFT)
		testing.expect_value(t, agent_defaults_binary_path(.Claude), "/opt/tools/bin/claude")
		press(&f, .A)
		press(&f, .X)
		testing.expect_value(t, agent_defaults_binary_path(.Claude), "")
		testing.expect_value(t, g_app.composer_field.len, 0)
		press(&f, .Escape, 0)
	}

	g_app.dark_mode = false
	settle(&f, 10)
	shot(&f, png, has_png, "02-settings-agents-light")
	// Suggest next message: Claude switched on, and Codex's block further down (each with its usage line).
	g_app.prompt_suggestions = true
	defer g_app.prompt_suggestions = false
	for dark in ([?]bool{true, false}) {
		g_app.dark_mode = dark
		g_app.settings_scroll.offset = 0
		settle(&f, 10)
		shot(&f, png, has_png, dark ? "03-agents-suggest-dark" : "03-agents-suggest-light")
		g_app.settings_scroll.offset = 330
		settle(&f, 30)
		shot(&f, png, has_png, dark ? "04-agents-codex-dark" : "04-agents-codex-light")
	}
	g_app.settings_scroll.offset = 0
	g_app.dark_mode = true
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

	// 2. Schedule editor: scoped Intelligence slider does NOT mutate composer global effort!
	effort_select(.Claude, .Low) // composer is Low
	list := []Sched_C{
		{
			id = "s-effort",
			name = "Nightly architecture review",
			prompt = "Audit the parser and check for regressions.",
			model_id = "claude-opus-5-5",
			effort = .High,
			extra_args = "--max-turns 15",
			rule = Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 9 * 60},
			next_due = diri_now_unix() + 3600,
		},
	}
	g_sched_ui.list = list
	defer g_sched_ui.list = nil
	g_sched_ui.loaded = true
	g_sched_ui.version += 1

	// Schedule Detail view
	sched_page_open(&g_app, .Detail, "s-effort")
	settle(&f)
	shot(&f, png, has_png, "03-sched-detail-dark")

	// Schedule Editor view
	sched_ed_begin(&g_app, &g_sched_ui.list[0])
	settle(&f)
	testing.expect_value(t, g_sched_ed.effort, Effort_Level.High)
	testing.expect_value(t, field_str(&g_sched_ed.args_f), "--max-turns 15")
	shot(&f, png, has_png, "04-sched-editor-dark")

	// Open Agent picker inside schedule editor -> shows Intelligence slider!
	ar := g_sched_ed.ctl[.Agent]
	click(&f, ar.x + ar.w * 0.5, ar.y + ar.h * 0.5)
	settle(&f, 20)
	testing.expect_value(t, g_sched_ed.pop, Ed_Pop.Model)
	shot(&f, png, has_png, "05-sched-editor-picker-dark")

	// Step effort up inside the schedule editor via Right arrow -> changes schedule effort to XHigh,
	// while composer's global Claude effort remains Low!
	_ = frame(&f, Event{kind = .Key_Down, key = .Right})
	settle(&f, 10)
	testing.expect_value(t, g_sched_ed.effort, Effort_Level.XHigh)
	testing.expect_value(t, effort_selected(.Claude), Effort_Level.Low)
	shot(&f, png, has_png, "06-sched-editor-picker-xhigh")

	g_app.dark_mode = false
	settle(&f, 10)
	shot(&f, png, has_png, "07-sched-editor-picker-light")
}

@(test)
test_agent_defaults_binary_env_enable_and_diag :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()

	// 1. Env var parsing validates keys and preserves quoted values / last-wins.
	pairs := agent_defaults_parse_env_vars(`ANTHROPIC_BASE_URL=https://proxy.example.com, 123BAD=nope CUSTOM_HDR="a b" CUSTOM_HDR=override`)
	testing.expect_value(t, len(pairs), 2)
	if len(pairs) == 2 {
		testing.expect_value(t, pairs[0].key, "ANTHROPIC_BASE_URL")
		testing.expect_value(t, pairs[0].value, "https://proxy.example.com")
		testing.expect_value(t, pairs[1].key, "CUSTOM_HDR")
		testing.expect_value(t, pairs[1].value, "override")
	}

	// 2. Custom binary_path + env_vars apply directly to argv via /usr/bin/env (zero shell).
	agent_defaults_set_binary_path(.Claude, "/opt/custom/bin/claude")
	agent_defaults_set_env_vars(.Claude, "ANTHROPIC_BASE_URL=https://gw.local API_TIMEOUT=30")
	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "hi")
	applied := agent_defaults_apply_argv(.Claude, &argv)
	testing.expect(t, applied, "custom binary path applied")
	testing.expect(t, len(argv) >= 5 && string(argv[0]) == "/usr/bin/env", "wrapped with /usr/bin/env")
	has_bin, has_url, has_to := false, false, false
	for a in argv {
		if a == nil do continue
		s := string(a)
		if s == "/opt/custom/bin/claude" do has_bin = true
		if s == "ANTHROPIC_BASE_URL=https://gw.local" do has_url = true
		if s == "API_TIMEOUT=30" do has_to = true
	}
	testing.expect(t, has_bin, "custom executable placed in argv")
	testing.expect(t, has_url, "env var 1 injected")
	testing.expect(t, has_to, "env var 2 injected")

	// 3. Snapshot JSON exposes env_var_keys only (never raw secret values!).
	snap := agent_defaults_snapshot_json()
	testing.expect(t, strings.contains(snap, `"binary_path":"/opt/custom/bin/claude"`), snap)
	testing.expect(t, strings.contains(snap, `"ANTHROPIC_BASE_URL"`), snap)
	testing.expect(t, !strings.contains(snap, "https://gw.local"), "snapshot must not leak env values")

	// 4. Enable/disable hides built-in providers and ACP agents from model picker rows.
	cat := [3]Model_Spec{
		{id = "claude-opus-5-5", label = "Claude Opus", provider = .Claude},
		{id = "gpt-5.4", label = "GPT-5.4", provider = .Codex},
		{id = "acp:opencode", label = "OpenCode", provider = .Acp},
	}
	agent_defaults_set_enabled(.Codex, false)
	agent_defaults_set_acp_enabled("acp:opencode", false)
	rows := picker_rows_for(cat[:], "", "")
	for r in rows {
		if r.kind == .Model {
			testing.expect(t, cat[r.mi].provider != .Codex, "disabled Codex hidden from picker")
			testing.expect(t, cat[r.mi].id != "acp:opencode", "disabled ACP hidden from picker")
		}
	}

	// 5. Diagnostic probe detects missing custom binary cleanly.
	agent_defaults_set_binary_path(.Codex, "/nonexistent/path/to/codex-bin")
	diag := agent_diag_probe_sync(.Codex)
	testing.expect_value(t, diag.state, Agent_Diag_State.Custom_Missing)
	testing.expect(t, diag.custom)
}

// Grok's argv already waits for the login-shell PATH (shell_env.odin): a custom binary path replaces
// the program after the wrapper, never the wrapper itself, and a PATH set in the defaults wins.
@(test)
test_agent_defaults_custom_bin_behind_login_path_wrapper :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	agent_defaults_reset_test()
	defer agent_defaults_reset_test()
	prev_pub, prev_wait := g_shell_env_test_publish, g_shell_env_test_wait_only
	defer {
		g_shell_env_test_publish = prev_pub
		g_shell_env_test_wait_only = prev_wait
	}
	g_shell_env_test_publish = "/tmp/diri-test-login-path"
	g_shell_env_test_wait_only = true

	grok := Grok_Cli_Info{path = "/opt/grok/bin/grok"}
	argv := grok_acp_argv(.Ask, nil, grok)
	testing.expect(t, cli_argv_wrapped_at(argv[:], 2), "grok waits for the PATH")

	agent_defaults_set_binary_path(.Grok, "/opt/custom/bin/grok")
	testing.expect(t, agent_defaults_apply_argv(.Grok, &argv))
	testing.expect(t, cli_argv_wrapped_at(argv[:], 2), "the wrapper stays in front")
	testing.expect_value(t, string(argv[2 + CLI_WAIT_PATH_ARGS - 1]), "/opt/custom/bin") // its dir goes first on PATH
	testing.expect_value(t, string(argv[2 + CLI_WAIT_PATH_ARGS]), "/opt/custom/bin/grok")
	wrappers := 0
	for a in argv do if a != nil && string(a) == CLI_WAIT_PATH_NAME do wrappers += 1
	testing.expect_value(t, wrappers, 1)

	agent_defaults_set_env_vars(.Grok, "PATH=/only/here")
	argv2 := grok_acp_argv(.Ask, nil, grok)
	testing.expect(t, agent_defaults_apply_argv(.Grok, &argv2))
	for a in argv2 do if a != nil do testing.expect(t, string(a) != CLI_WAIT_PATH_NAME, "a PATH from the defaults is used as is")
	prog := -1
	for a, i in argv2 do if a != nil && string(a) == "/opt/custom/bin/grok" do prog = i
	testing.expect(t, prog > 0 && string(argv2[prog - 1]) != "/opt/custom/bin", "no leftover wrapper args")
}

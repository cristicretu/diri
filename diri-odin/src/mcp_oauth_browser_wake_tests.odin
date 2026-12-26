package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// ── Feature 1: Proactive MCP OAuth refresh scheduling, backoff & Turn off ────

@(test)
test_mcpx_oauth_proactive_refresh_schedule_and_backoff :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. expires_at computation & expires_in parsing (int, float, numeric string, invalid).
	testing.expect_value(t, mcpx_compute_expires_at(1_800_000_000, 3600), i64(1_800_003_600))
	testing.expect_value(t, mcpx_compute_expires_at(1_800_000_000, 0), i64(0))
	testing.expect_value(t, mcpx_compute_expires_at(1_800_000_000, -10), i64(0))
	testing.expect_value(t, mcpx_compute_expires_at(0, 3600), i64(0))

	parse_exp :: proc(js: string) -> i64 {
		v, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
		if err != .None do return -1
		return mcpx_parse_expires_in(v.(json.Object))
	}
	testing.expect_value(t, parse_exp(`{"expires_in":3600}`), i64(3600))
	testing.expect_value(t, parse_exp(`{"expires_in":1800.0}`), i64(1800))
	testing.expect_value(t, parse_exp(`{"expires_in":"900"}`), i64(900))
	testing.expect_value(t, parse_exp(`{"expires_in":"bad"}`), i64(0))
	testing.expect_value(t, parse_exp(`{}`), i64(0))

	// 2. Proactive refresh lead window (< 5 min remaining) and long-idle fallback (12h).
	now := i64(1_800_000_000)
	tok := Mcpx_Token{
		access         = "at-1",
		refresh        = "rt-1",
		token_endpoint = "https://auth.example.com/token",
		expires_at     = now + MCPX_REFRESH_LEAD_S + 1,
		refreshed_at   = now - 60,
	}
	testing.expect(t, !mcpx_token_needs_proactive_refresh(&tok, now), "more than 5m left should not refresh yet")

	tok.expires_at = now + MCPX_REFRESH_LEAD_S
	testing.expect(t, mcpx_token_needs_proactive_refresh(&tok, now), "exactly 5m left should refresh proactively")

	tok.expires_at = now - 30
	testing.expect(t, mcpx_token_needs_proactive_refresh(&tok, now), "already expired token should refresh")

	// Unknown expires_at (0): refreshes periodically after 12h idle.
	tok.expires_at = 0
	tok.refreshed_at = now - MCPX_REFRESH_IDLE_S + 1
	testing.expect(t, !mcpx_token_needs_proactive_refresh(&tok, now), "recently refreshed token without expires_at waits")
	tok.refreshed_at = now - MCPX_REFRESH_IDLE_S
	testing.expect(t, mcpx_token_needs_proactive_refresh(&tok, now), "long-idle token without expires_at refreshes")

	// Missing refresh_token or access_token never triggers proactive refresh.
	no_rt := tok
	no_rt.refresh = ""
	testing.expect(t, !mcpx_token_needs_proactive_refresh(&no_rt, now))
	no_at := tok
	no_at.access = ""
	testing.expect(t, !mcpx_token_needs_proactive_refresh(&no_at, now))

	// 3. Exponential backoff sequence (60, 120, 240, 480, 960, 1800, capped at 1800).
	testing.expect_value(t, mcpx_refresh_backoff_s(0), i64(0))
	testing.expect_value(t, mcpx_refresh_backoff_s(1), i64(60))
	testing.expect_value(t, mcpx_refresh_backoff_s(2), i64(120))
	testing.expect_value(t, mcpx_refresh_backoff_s(3), i64(240))
	testing.expect_value(t, mcpx_refresh_backoff_s(4), i64(480))
	testing.expect_value(t, mcpx_refresh_backoff_s(5), i64(960))
	testing.expect_value(t, mcpx_refresh_backoff_s(6), i64(1800))
	testing.expect_value(t, mcpx_refresh_backoff_s(12), i64(1800))

	// 4. In-flight & backoff gating via mcpx_collect_proactive_refreshes + mcpx_refresh_record_outcome.
	sync.mutex_lock(&g_mcpx_test_mu)
	defer sync.mutex_unlock(&g_mcpx_test_mu)
	mcpx_shutdown()
	tmp_dir, derr := os.make_directory_temp("", "diri-oauth-refresh-*", context.temp_allocator)
	testing.expect(t, derr == nil, "temp dir created")
	if derr != nil do return
	defer os.remove_all(tmp_dir)
	mcpx_boot(tmp_dir)
	defer mcpx_shutdown()

	{
		context.allocator = runtime.heap_allocator()
		sync.mutex_lock(&g_mcpx.mu)
		append(&g_mcpx.cfg.servers, Mcpx_Server{
			id = strings.clone("m-due"), name = strings.clone("Linear"), slug = strings.clone("linear"),
			url = strings.clone("https://mcp.linear.app/mcp"), enabled = true, auth = .OAuth,
		})
		append(&g_mcpx.cfg.servers, Mcpx_Server{
			id = strings.clone("m-off"), name = strings.clone("Notion"), slug = strings.clone("notion"),
			url = strings.clone("https://mcp.notion.com/mcp"), enabled = false, auth = .OAuth,
		})
		append(&g_mcpx.cfg.servers, Mcpx_Server{
			id = strings.clone("m-fresh"), name = strings.clone("Slack"), slug = strings.clone("slack"),
			url = strings.clone("https://mcp.slack.com/mcp"), enabled = true, auth = .OAuth,
		})
		sec_due := mcpx_secret_for(&g_mcpx.secrets, "m-due", true)
		sec_due.token = Mcpx_Token{
			access = strings.clone("at-due"), refresh = strings.clone("rt-due"),
			token_endpoint = strings.clone("https://auth.linear.app/token"),
			expires_at = now + 120, refreshed_at = now - 3480,
		}
		sec_off := mcpx_secret_for(&g_mcpx.secrets, "m-off", true)
		sec_off.token = Mcpx_Token{
			access = strings.clone("at-off"), refresh = strings.clone("rt-off"),
			token_endpoint = strings.clone("https://auth.notion.so/token"),
			expires_at = now + 60, refreshed_at = now - 3540,
		}
		sec_fresh := mcpx_secret_for(&g_mcpx.secrets, "m-fresh", true)
		sec_fresh.token = Mcpx_Token{
			access = strings.clone("at-fresh"), refresh = strings.clone("rt-fresh"),
			token_endpoint = strings.clone("https://slack.com/oauth/token"),
			expires_at = now + 3600, refreshed_at = now,
		}
		// Verify additive secrets round-trip persists expires_at and refreshed_at.
		testing.expect(t, mcpx_secrets_save(tmp_dir, &g_mcpx.secrets))
		sync.mutex_unlock(&g_mcpx.mu)
	}

	reloaded: Mcpx_Secrets
	defer mcpx_secrets_destroy(&reloaded)
	mcpx_secrets_load(tmp_dir, &reloaded)
	if sec := mcpx_secret_for(&reloaded, "m-due"); testing.expect(t, sec != nil) {
		testing.expect_value(t, sec.token.expires_at, now + 120)
		testing.expect_value(t, sec.token.refreshed_at, now - 3480)
	}

	// First collect picks only enabled due server ("m-due") and marks it in_flight.
	due1 := mcpx_collect_proactive_refreshes(now, context.temp_allocator)
	testing.expect_value(t, len(due1), 1)
	if len(due1) == 1 do testing.expect_value(t, due1[0], "m-due")

	// While in_flight, second collect returns empty.
	due2 := mcpx_collect_proactive_refreshes(now + 10, context.temp_allocator)
	testing.expect_value(t, len(due2), 0)

	// Record transient failure -> 60s backoff; skipped at now+30, eligible at now+60.
	mcpx_refresh_record_outcome("m-due", .Transient_Error, now)
	due3 := mcpx_collect_proactive_refreshes(now + 30, context.temp_allocator)
	testing.expect_value(t, len(due3), 0)

	due4 := mcpx_collect_proactive_refreshes(now + 60, context.temp_allocator)
	testing.expect_value(t, len(due4), 1)

	// Second transient failure -> 120s backoff.
	mcpx_refresh_record_outcome("m-due", .Transient_Error, now + 60)
	testing.expect_value(t, len(mcpx_collect_proactive_refreshes(now + 179, context.temp_allocator)), 0)
	testing.expect_value(t, len(mcpx_collect_proactive_refreshes(now + 180, context.temp_allocator)), 1)

	// Recording .Ok clears backoff completely.
	mcpx_refresh_record_outcome("m-due", .Ok, now + 180)
	sync.mutex_lock(&g_mcpx.mu)
	testing.expect(t, mcpx_refresh_state_for_locked(&g_mcpx, "m-due", false) == nil, "backoff cleared on Ok")
	sync.mutex_unlock(&g_mcpx.mu)
}

@(test)
test_mcpx_signin_notice_turn_off_toggle :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// Verify expired sign-in copy across all locales.
	exp_srv := Mcpx_Ui_Server{enabled = true, auth = "oauth", status = "sign_in", error = "Sign-in expired.", url = "https://mcp.linear.app/mcp"}
	w_en, bad_en := mcpx_ui_status_words(.EN, &exp_srv, 1_800_000_000)
	testing.expect(t, w_en == "Sign-in expired" && bad_en, "EN expired copy")
	w_es, bad_es := mcpx_ui_status_words(.ES, &exp_srv, 1_800_000_000)
	testing.expect(t, len(w_es) > 0 && bad_es, "ES expired copy")
	w_zh, bad_zh := mcpx_ui_status_words(.ZH, &exp_srv, 1_800_000_000)
	testing.expect(t, len(w_zh) > 0 && bad_zh, "ZH expired copy")
	w_ja, bad_ja := mcpx_ui_status_words(.JA, &exp_srv, 1_800_000_000)
	testing.expect(t, len(w_ja) > 0 && bad_ja, "JA expired copy")
	w_ko, bad_ko := mcpx_ui_status_words(.KO, &exp_srv, 1_800_000_000)
	testing.expect(t, len(w_ko) > 0 && bad_ko, "KO expired copy")

	saved_ui := g_mcpx_ui
	saved_page := g_mcpx_page
	saved_pal := g_mcpx_pal
	defer {
		virtual.arena_destroy(&g_mcpx_ui.arena)
		virtual.arena_destroy(&g_mcpx_ui.imp_arena)
		g_mcpx_ui = saved_ui
		g_mcpx_page = saved_page
		g_mcpx_pal = saved_pal
	}
	g_mcpx_ui = {}
	g_mcpx_page = Mcpx_Page{rename_row = -1, focus = -1}
	g_mcpx_pal = {}

	ev := `{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[` +
		`{"id":"m-lin","name":"Linear","slug":"linear","preset":"linear","url":"https://mcp.linear.app/mcp","enabled":true,"auth":"oauth","signed_in":false,"status":"sign_in","tools":0,"error":"Sign-in expired."},` +
		`{"id":"m-slk","name":"Slack","slug":"slack","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""}` +
		`],"activity":[]}`
	v, perr := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	mcpx_ui_parse(&g_mcpx_ui, v.(json.Object))

	// Draw Settings › MCP servers into a dummy draw list to populate button rects.
	quads := make([]Quad, 2048, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	th := theme_build(.Neutral, true, false)
	g_mcpx_page.drawn_at = {} // avoid refresh side-effect issues; client is disconnected
	pane := Rect{0, 0, 700, 500}
	_ = mcpx_settings_draw(&dl, &g_app, pane, &th, -100, -100, true, 1.0 / 60.0)

	// Row 0 (Linear, needs sign-in) has both Sign in and Turn off; Turn off sits left of Sign in with no overlap.
	sr := g_mcpx_page.signin_r[0]
	or := g_mcpx_page.turn_off_r[0]
	testing.expect(t, sr.w > 0 && sr.h > 0, "Sign in button laid out")
	testing.expect(t, or.w > 0 && or.h > 0, "Turn off button laid out next to Sign in")
	testing.expect(t, or.x + or.w < sr.x, "Turn off does not overlap Sign in")
	// Row 1 (Slack, already connected) has neither Sign in nor Turn off button.
	testing.expect_value(t, g_mcpx_page.signin_r[1].w, f32(0))
	testing.expect_value(t, g_mcpx_page.turn_off_r[1].w, f32(0))

	// Clicking Turn off in Settings disables Linear immediately.
	testing.expect(t, g_mcpx_ui.servers[0].enabled)
	clicked := mcpx_settings_click(&g_app, or.x + or.w * 0.5, or.y + or.h * 0.5)
	testing.expect(t, clicked, "Turn off click consumed")
	testing.expect(t, !g_mcpx_ui.servers[0].enabled, "Linear disabled by Turn off click")

	// Re-enable Linear and verify Turn off in /mcp palette also disables it cleanly without triggering sign-in.
	g_mcpx_ui.servers[0].enabled = true
	g_mcpx_pal.open = true
	g_mcpx_pal.scale = spring_init(1.0)
	dl.count = 0
	ime: [4]f32
	_ = mcpx_palette_draw(&dl, &g_app, &th, 900, 640, -100, -100, 1.0 / 60.0, &ime)
	pal_off := g_mcpx_pal.rows[0].turn_off_r
	pal_in := g_mcpx_pal.rows[0].action_r
	testing.expect(t, pal_in.w > 0 && pal_off.w > 0, "palette sign-in row has both Sign in and Turn off")
	testing.expect(t, pal_off.x + pal_off.w < pal_in.x, "palette Turn off does not overlap Sign in")
	ev_click := Event{kind = .Mouse_Down, x = pal_off.x + pal_off.w * 0.5, y = pal_off.y + pal_off.h * 0.5}
	testing.expect(t, mcpx_palette_event(&g_app, ev_click, 900, 640), "palette Turn off click consumed")
	testing.expect(t, !g_mcpx_ui.servers[0].enabled, "Linear disabled by palette Turn off click")
}

// ── Feature 2: Terminal-to-Browser URL validation, shim & daemon routing ─────

@(test)
test_term_browser_url_validation_and_shim :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Valid http:// and https:// URLs.
	good := []string{
		"https://github.com/login/device?user_code=ABCD-1234",
		"http://localhost:5173/dashboard?tab=1&mode=dev#top",
		"http://127.0.0.1:3000/",
		"http://[::1]:8080/oauth/callback?code=abc&state=xyz",
		"HTTPS://Example.COM/path/to/page",
		"  https://vercel.com/oauth/device  ",
	}
	for u in good {
		clean, err := term_browser_validate_url(u)
		testing.expectf(t, err == .None && len(clean) > 0, "expected valid URL for %q, got %v", u, err)
	}

	// Unsafe schemes, injection metacharacters, control chars, missing hosts.
	Bad :: struct {url: string, err: Term_Browser_Url_Err}
	bad := []Bad{
		{"", .Empty},
		{"   ", .Empty},
		{"javascript:alert(1)", .Invalid_Scheme},
		{"JAVASCRIPT:void(0)", .Invalid_Scheme},
		{"file:///etc/passwd", .Invalid_Scheme},
		{"data:text/html,hi", .Invalid_Scheme},
		{"ssh://user@host", .Invalid_Scheme},
		{"about:blank", .Invalid_Scheme},
		{"example.com", .Invalid_Scheme},
		{"https://", .Missing_Host},
		{"http:///path", .Missing_Host},
		{"http://:3000", .Missing_Host},
		{"https://-bad.example.com", .Missing_Host},
		{"https://example.com/$(whoami)", .Unsafe_Char},
		{"https://example.com/`id`", .Unsafe_Char},
		{"https://example.com/;rm -rf /", .Unsafe_Char},
		{"https://example.com/|cat", .Unsafe_Char},
		{"https://example.com/a b", .Unsafe_Char},
		{"https://example.com/\nfoo", .Unsafe_Char},
		{"https://example.com/'quote'", .Unsafe_Char},
		{`https://example.com/"quote"`, .Unsafe_Char},
		{"https://example.com/<script>", .Unsafe_Char},
	}
	for b in bad {
		_, err := term_browser_validate_url(b.url)
		testing.expectf(t, err == b.err, "URL %q: got %v, want %v", b.url, err, b.err)
	}

	too_long := strings.concatenate({"https://example.com/", strings.repeat("a", OPEN_LINK_MAX, context.temp_allocator)}, context.temp_allocator)
	_, lerr := term_browser_validate_url(too_long)
	testing.expect_value(t, lerr, Term_Browser_Url_Err.Too_Long)

	// Shim script creation & executable permissions (POSIX).
	when ODIN_OS != .Windows {
		tmp_dir, derr := os.make_directory_temp("", "diri-browser-shim-*", context.temp_allocator)
		testing.expect(t, derr == nil)
		if derr == nil {
			defer os.remove_all(tmp_dir)
			shim, ok := term_browser_ensure_shim(tmp_dir, "/Applications/Diri App/Contents/MacOS/diri-odin", context.temp_allocator)
			testing.expect(t, ok && os.exists(shim), "shim created")
			data, rerr := os.read_entire_file_from_path(shim, context.temp_allocator)
			testing.expect(t, rerr == nil)
			script := string(data)
			testing.expect(t, strings.has_prefix(script, "#!/bin/sh\n"), "POSIX shebang")
			testing.expect(t, strings.contains(script, `--open-url "$@"`), "passes args safely without expansion")
			testing.expect(t, strings.contains(script, `'/Applications/Diri App/Contents/MacOS/diri-odin'`), "single-quotes exe path with spaces")
			st: posix.stat_t
			if posix.stat(strings.clone_to_cstring(shim, context.temp_allocator), &st) == .OK {
				testing.expect_value(t, u32(posix.mode_number(st.st_mode)) & 0o777, u32(0o700))
			}
		}
	}
}

@(test)
test_term_browser_daemon_routing_and_degradation :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	defer {
		for &c in d.clients {
			delete(c.rx_buf)
			delete(c.tx)
		}
		delete(d.clients)
	}

	// Capture daemon replies over a real non-blocking pipe.
	pr, pw := mcpx_pipe()
	testing.expect(t, pr >= 0 && pw >= 0)
	if pr < 0 || pw < 0 do return
	defer diri_fd_close(pr)
	defer diri_fd_close(pw)

	// Capture broadcasts to a simulated attached app client.
	app_r, app_w := mcpx_pipe()
	testing.expect(t, app_r >= 0 && app_w >= 0)
	if app_r < 0 || app_w < 0 do return
	defer diri_fd_close(app_r)
	defer diri_fd_close(app_w)

	read_all_nb :: proc(fd: i32) -> string {
		buf: [4096]u8
		n := diri_fd_read_nonblock(fd, raw_data(buf[:]), i32(len(buf)))
		return n > 0 ? strings.clone(string(buf[:n]), context.temp_allocator) : ""
	}

	prev_test_app := g_term_browser_test_app
	defer g_term_browser_test_app = prev_test_app

	// 1. No GUI client attached -> degrades gracefully with fallback=true.
	g_term_browser_test_app = false
	daemon_handle_client_line(&d, pw, `{"op":"open_browser_url","url":"https://github.com/login/device","session_id":"term-1","split":"right"}`)
	rep1 := read_all_nb(pr)
	testing.expect(t, strings.contains(rep1, `"ok":false`) && strings.contains(rep1, `"fallback":true`), rep1)

	// 2. Unsafe URL -> rejected with fallback=false even when no GUI is attached.
	daemon_handle_client_line(&d, pw, `{"op":"open_browser_url","url":"javascript:alert(1)","session_id":"term-1"}`)
	rep2 := read_all_nb(pr)
	testing.expect(t, strings.contains(rep2, `"ok":false`) && strings.contains(rep2, `"fallback":false`), rep2)

	// 3. Attached GUI client -> routes into Diri browser pane (on platforms with HAS_BROWSER).
	append(&d.clients, Daemon_Client_Conn{fd = app_w, is_app = true})
	daemon_handle_client_line(&d, pw, `{"op":"open_browser_url","url":"http://localhost:5173/preview","session_id":"term-1","split":"right"}`)
	rep3 := read_all_nb(pr)
	when HAS_BROWSER {
		testing.expect(t, strings.contains(rep3, `"ok":true`) && strings.contains(rep3, `"routed":"diri"`), rep3)
		app_ev := read_all_nb(app_r)
		testing.expect(t, strings.contains(app_ev, `"ev":"open_tool_tab"`), app_ev)
		testing.expect(t, strings.contains(app_ev, `"kind":"browser"`), app_ev)
		testing.expect(t, strings.contains(app_ev, `"url":"http://localhost:5173/preview"`), app_ev)
		testing.expect(t, strings.contains(app_ev, `"target_session_id":"term-1"`), app_ev)
	} else {
		testing.expect(t, strings.contains(rep3, `"fallback":true`), rep3)
	}
}

// ── Feature 3: notify_on_completion wake-caller on diri_open_session ─────────

@(test)
test_open_session_notify_on_completion_wake_and_idempotency :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// 1. Verify MCP tool schema exposes `notify_on_completion`.
	srv := Mcp_Server{}
	list_reply, has_reply := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`, context.temp_allocator)
	testing.expect(t, has_reply && strings.contains(list_reply, `"notify_on_completion"`), "schema includes notify_on_completion")

	// 2. Concise notice formatting.
	n1 := daemon_format_completion_notice("t-child-1", "Run benchmarks", "completed", "")
	testing.expect(t, strings.contains(n1, "t-child-1") && strings.contains(n1, "Run benchmarks") && strings.contains(n1, "completed"), n1)
	n2 := daemon_format_completion_notice("t-child-2", "", "failed", "exit code 1")
	testing.expect(t, strings.contains(n2, "t-child-2") && strings.contains(n2, "failed") && strings.contains(n2, "exit code 1"), n2)

	// 3. Daemon open_session with notify_on_completion=true + completion wake + idempotency.
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	append(&d.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-caller"),
		title    = strings.clone("Lead coordinator"),
		cwd      = strings.clone("/tmp/diri"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
	})

	// Launch child with notify_on_completion=true and empty parent_session_id (proves wake works even without parent nesting!).
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Audit OAuth tokens","cwd":"/tmp/diri","caller_session_id":"t-caller","parent_session_id":"","notify_on_completion":true}`)
	testing.expect_value(t, len(d.state.threads), 2)
	child_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	testing.expect(t, d.state.threads[0].notify_on_completion, "notify_on_completion stored on child")
	testing.expect_value(t, d.state.threads[0].notify_caller_id, "t-caller")
	testing.expect(t, !d.state.threads[0].notify_completion_sent, "not sent before completion")

	// Additive state serialization round-trip preserves notify fields.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, false)
	rt: Store_State
	defer store_state_destroy(&rt)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &rt))
	testing.expect(t, len(rt.threads) == 2 && rt.threads[0].notify_on_completion && rt.threads[0].notify_caller_id == "t-caller" && !rt.threads[0].notify_completion_sent)

	// Usage-limit pause defers wake notice until resumed run finishes.
	d.state.threads[0].limit.resume_at = diri_now_unix() + 600
	testing.expect(t, !daemon_notify_completion_on_finish(&d, child_id, false, 0), "deferred while paused on usage limit")
	d.state.threads[0].limit.resume_at = 0

	// First completion delivers wake-up relay message to caller.
	testing.expect(t, daemon_notify_completion_on_finish(&d, child_id, false, 0), "first completion wakes caller")
	ci := store_find_thread(&d.state, child_id)
	pi := store_find_thread(&d.state, "t-caller")
	testing.expect(t, d.state.threads[ci].notify_completion_sent, "marked sent")
	testing.expect(t, d.state.threads[pi].relay_check, "caller marked for relay pump wake-up")
	testing.expect_value(t, len(d.state.threads[pi].messages), 1)
	if len(d.state.threads[pi].messages) == 1 {
		m := &d.state.threads[pi].messages[0]
		testing.expect(t, m.mention.relay && m.mention.agent_only, "agent-only relay wake message")
		testing.expect(t, strings.contains(m.text, child_id), m.text)
		testing.expect(t, strings.contains(m.text, "Audit OAuth tokens"), m.text)
		testing.expect(t, strings.contains(m.text, "completed"), m.text)
	}

	// Second call is strictly idempotent (zero duplicate notices).
	testing.expect(t, !daemon_notify_completion_on_finish(&d, child_id, false, 0), "second call is idempotent no-op")
	testing.expect_value(t, len(d.state.threads[pi].messages), 1)

	// 4. Failed child notifies caller with outcome: failed + error detail.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Compile Linux check","cwd":"/tmp/diri","caller_session_id":"t-caller","parent_session_id":"t-caller","notify_on_completion":true}`)
	fail_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	d.state.threads[0].last_error = strings.clone("exit status 1")
	testing.expect(t, daemon_notify_completion_on_finish(&d, fail_id, false, 1))
	pi = store_find_thread(&d.state, "t-caller")
	testing.expect_value(t, len(d.state.threads[pi].messages), 2)
	if len(d.state.threads[pi].messages) == 2 {
		m := &d.state.threads[pi].messages[1]
		testing.expect(t, strings.contains(m.text, fail_id) && strings.contains(m.text, "failed") && strings.contains(m.text, "exit status 1"), m.text)
	}

	// 5. Stopped child notifies caller with outcome: stopped.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Long soak","cwd":"/tmp/diri","caller_session_id":"t-caller","notify_on_completion":true}`)
	stop_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	testing.expect(t, daemon_notify_completion_on_finish(&d, stop_id, true, 0))
	pi = store_find_thread(&d.state, "t-caller")
	testing.expect_value(t, len(d.state.threads[pi].messages), 3)
	if len(d.state.threads[pi].messages) == 3 {
		m := &d.state.threads[pi].messages[2]
		testing.expect(t, strings.contains(m.text, stop_id) && strings.contains(m.text, "stopped"), m.text)
	}

	// 6. Default (notify_on_completion=false) does NOT send wake notice.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","title":"Silent child","cwd":"/tmp/diri","caller_session_id":"t-caller"}`)
	silent_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	testing.expect(t, !daemon_notify_completion_on_finish(&d, silent_id, false, 0))
	pi = store_find_thread(&d.state, "t-caller")
	testing.expect_value(t, len(d.state.threads[pi].messages), 3)
}

// ── Visual PR Headless 2x Retina Metal PNG Test ──────────────────────────────
// Run with:
//   odin test src -define:MCP_BROWSER_WAKE_PNG_OUT=/tmp/shots -define:ODIN_TEST_NAMES=diri.test_mcp_browser_wake_png ...

MCP_BROWSER_WAKE_PNG_OUT :: #config(MCP_BROWSER_WAKE_PNG_OUT, "")

@(test)
test_mcp_browser_wake_png :: proc(t: ^testing.T) {
	when MCP_BROWSER_WAKE_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-vpr-mbw-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_ui := g_mcpx_ui
	saved_page := g_mcpx_page
	saved_pal := g_mcpx_pal
	saved_tier := g_app.size_tier
	saved_locale := g_app.locale
	saved_scroll := g_app.settings_scroll
	defer {
		virtual.arena_destroy(&g_mcpx_ui.arena)
		virtual.arena_destroy(&g_mcpx_ui.imp_arena)
		g_mcpx_ui = saved_ui
		g_mcpx_page = saved_page
		g_mcpx_pal = saved_pal
		g_app.size_tier = saved_tier
		g_app.locale = saved_locale
		g_app.settings_scroll = saved_scroll
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory_all(MCP_BROWSER_WAKE_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.locale = .EN
	g_app.settings_scroll = {}
	g_mcpx_ui = {}
	g_mcpx_page = Mcpx_Page{rename_row = -1, focus = -1}
	g_mcpx_pal = {}

	now_ms := (diri_now_unix() - 180) * 1000
	ev := fmt.tprintf(
		`{{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[` +
		`{{"id":"m1","name":"Linear","slug":"linear","preset":"linear","url":"https://mcp.linear.app/mcp","enabled":true,"auth":"oauth","signed_in":false,"status":"sign_in","tools":0,"error":"Sign-in expired."}},` +
		`{{"id":"m2","name":"Notion","slug":"notion","preset":"notion","url":"https://mcp.notion.com/mcp","enabled":true,"auth":"oauth","signed_in":false,"status":"idle","tools":0,"error":""}},` +
		`{{"id":"m3","name":"Slack","slug":"slack","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""}},` +
		`{{"id":"m4","name":"Sentry","slug":"sentry","preset":"sentry","url":"https://mcp.sentry.dev/mcp","enabled":false,"auth":"oauth","signed_in":false,"status":"idle","tools":0,"error":""}}` +
		`],"activity":[{{"at":%d,"ms":95,"ok":true,"session":"s1","server":"m3","tool":"slack_read_channel"}}]}}`,
		now_ms,
	)
	v, perr := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	mcpx_ui_parse(&g_mcpx_ui, v.(json.Object))

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	// 1. Settings › MCP servers card (Dark + Light) showing Sign in + quiet Turn off controls.
	for dark in ([2]bool{true, false}) {
		w, h := f32(720), f32(430)
		th := theme_build(.Neutral, dark, false)
		dl := Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)
		pane := Rect{0, 0, w, h}
		// Header matching Settings › MCP servers
		draw_text_ellipsized(&dl, "MCP servers", 28, Rect{28, 18, w - 56, 26}, w - 56, 17.0, th.text, .Medium)
		// First pass computes button rects; second pass hovers the first Turn off button to show subtle hover contrast.
		g_app.settings_scroll = {}
		_ = mcpx_settings_draw(&dl, &g_app, pane, &th, -100, -100, true, 1.0 / 60.0)
		hx := g_mcpx_page.turn_off_r[0].x + g_mcpx_page.turn_off_r[0].w * 0.5
		hy := g_mcpx_page.turn_off_r[0].y + g_mcpx_page.turn_off_r[0].h * 0.5

		dl.count = 0
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)
		draw_text_ellipsized(&dl, "MCP servers", 28, Rect{28, 18, w - 56, 26}, w - 56, 17.0, th.text, .Medium)
		_ = mcpx_settings_draw(&dl, &g_app, pane, &th, hx, hy, true, 1.0 / 60.0)

		bg := th.surfaces[1]
		bg[3] = 1
		path := fmt.tprintf("%s/mcp-signin-turnoff-%s.png", MCP_BROWSER_WAKE_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 2. /mcp quick-connect palette (Dark + Light) showing Sign in + quiet Turn off controls.
	for dark in ([2]bool{true, false}) {
		w, h := f32(640), f32(560)
		th := theme_build(.Neutral, dark, false)
		dl := Draw_List{quads = quads, cap = qcap}
		g_mcpx_pal = {}
		g_mcpx_pal.open = true
		g_mcpx_pal.sel = 0
		g_mcpx_pal.scale = spring_init(1.0)
		ime: [4]f32

		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[0], 0)
		_ = mcpx_palette_draw(&dl, &g_app, &th, w, h, -100, -100, 1.0 / 60.0, &ime)
		hx := g_mcpx_pal.rows[0].turn_off_r.x + g_mcpx_pal.rows[0].turn_off_r.w * 0.5
		hy := g_mcpx_pal.rows[0].turn_off_r.y + g_mcpx_pal.rows[0].turn_off_r.h * 0.5

		dl.count = 0
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[0], 0)
		_ = mcpx_palette_draw(&dl, &g_app, &th, w, h, hx, hy, 1.0 / 60.0, &ime)

		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/mcp-palette-turnoff-%s.png", MCP_BROWSER_WAKE_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 3. Terminal-opened URL routed into Diri's browser pane (Dark + Light).
	for dark in ([2]bool{true, false}) {
		w, h := f32(960), f32(460)
		th := theme_build(.Neutral, dark, false)
		dl := Draw_List{quads = quads, cap = qcap}
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[0], 0)

		// Left pane: integrated terminal running `gh auth login --web` (42% width)
		split_x := f32(400)
		term_r := Rect{0, 0, split_x, h}
		draw_rect(&dl, term_r, surface_color(&th, 1), 0)
		draw_rect(&dl, Rect{0, 0, split_x, 38}, surface_color(&th, 1), 0)
		draw_rect(&dl, Rect{0, 38, split_x, 1}, th.border)
		draw_text_ellipsized(&dl, "zsh — dirijor", 14, Rect{14, 0, split_x - 28, 38}, split_x - 28, 12.5, th.text_secondary, .Medium)

		lines := [?]struct{txt: string, muted: bool}{
			{"~/fun/dirijor  gh auth login --web", false},
			{"", false},
			{"! First copy your one-time code: 7F2A-91C4", false},
			{"Opening https://github.com/login/device…", true},
			{"", false},
			{"Waiting for authentication to finish…", true},
		}
		ly := f32(56)
		for ln in lines {
			if len(ln.txt) > 0 {
				draw_text_ellipsized(&dl, ln.txt, 16, Rect{16, ly, split_x - 32, 20}, split_x - 32, 12.5, ln.muted ? th.text_muted : th.text, .Regular)
			}
			ly += 20
		}

		// Crisp 1pt vertical split divider
		draw_rect(&dl, Rect{split_x, 0, 1, h}, th.border)

		// Right pane: real Diri Browser_Tab_State toolbar with the terminal-opened URL
		browser_r := Rect{split_x + 1, 0, w - split_x - 1, h}
		bt: Browser_Tab_State
		browser_tab_init(&bt, "https://github.com/login/device")
		bt.can_go_back = false
		bt.can_go_forward = false
		bt.is_loading = false
		bt.editing_url = false
		ns := Browser_Native_State{}
		copy(ns.url[:], "https://github.com/login/device")
		copy(ns.title[:], "Device Activation · GitHub")
		_ = browser_tab_sync_native(&bt, &ns)

		geom, _ := draw_browser_toolbar(&dl, browser_r, &bt, true, &th, .Default, -100, -100, false, 1.0 / 60.0)

		// Clean preview content surface inside webview_r (since headless Metal has no live WKWebView)
		wv := geom.webview_r
		card_w := min(360.0, wv.w - 48.0)
		card_h := f32(196)
		cx := wv.x + (wv.w - card_w) * 0.5
		cy := wv.y + (wv.h - card_h) * 0.44
		draw_rect(&dl, Rect{cx, cy, card_w, card_h}, surface_color(&th, dark ? 2 : 3), 12.0, th.border, 1.0)
		draw_text_ellipsized(&dl, "Device activation", cx + 22, Rect{cx + 22, cy + 20, card_w - 44, 22}, card_w - 44, 15.0, th.text, .Medium)
		draw_text_ellipsized(&dl, "Enter the code shown in your terminal to continue.", cx + 22, Rect{cx + 22, cy + 46, card_w - 44, 18}, card_w - 44, 12.5, th.text_secondary, .Regular)
		code_r := Rect{cx + 22, cy + 80, card_w - 44, 38}
		draw_rect(&dl, code_r, surface_color(&th, dark ? 1 : 2), 8.0, th.border_strong, 1.0)
		draw_text_center(&dl, "7F2A - 91C4", code_r, 15.0, th.text, .Medium)
		btn_r := Rect{cx + 22, cy + 134, 104, 30}
		draw_ff_button(&dl, btn_r, "Continue", .Primary, &th, .Compact, false, false, false)

		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/terminal-browser-url-%s.png", MCP_BROWSER_WAKE_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}
}

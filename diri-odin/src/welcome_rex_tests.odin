package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Comprehensive fixtures and tests for Rex session import (`welcome_rex.odin`).
// Every test runs in-memory or against a scratch HOME so a developer's real Rex server is never touched.

@(private = "file")
Wl_Rex_Mock_Map :: struct {
	replies: map[string]string,
	calls:   int,
}

@(private = "file")
wl_rex_mock_runner :: proc(args: []string, user_data: rawptr, allocator: runtime.Allocator) -> ([]byte, bool) {
	m := (^Wl_Rex_Mock_Map)(user_data)
	if m == nil do return nil, false
	m.calls += 1
	key := strings.join(args, " ", context.temp_allocator)
	if val, ok := m.replies[key]; ok {
		return transmute([]byte)strings.clone(val, allocator), true
	}
	return nil, false
}

@(private = "file")
wl_rex_clean_test_home :: proc(tag: string) -> string {
	base := strings.trim_right(#directory, "/\\")
	if i := strings.last_index_any(base, "/\\"); i > 0 do base = base[:i]
	h := fmt.aprintf("%s/build/test-homes/%s-%d", base, tag, os.get_pid())
	wl_remove_tree(h)
	wl_mkdir_all(h)
	return h
}

@(test)
wl_test_rex_scan_agents_shells_and_filters :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := wl_rex_clean_test_home("rex-scan")
	defer { wl_remove_tree(home); delete(home) }
	wl_mkdir_all(fmt.tprintf("%s/code/app/.git", home))
	wl_mkdir_all(fmt.tprintf("%s/code/app/sub", home))
	wl_mkdir_all(fmt.tprintf("%s/code/my project", home))

	m := Wl_Rex_Mock_Map{replies = make(map[string]string)}
	defer delete(m.replies)

	m.replies["ls --json"] = `{"sessions":[
		{"session_id":"session:s1","label":"backend"},
		{"session_id":"session:s2","label":"my project"}
	]}`
	m.replies["api call server.status"] = `{"host_id":"host-local-1","instance_id":"inst-ephemeral-99"}`

	// Session 1: 2 windows (tiled + floating), splits, non-terminal block, remote block.
	m.replies["session inspect session:s1 --json"] = `{"session_id":"session:s1","label":"backend","windows":[
		{"window_id":"w1","label":"Window aabbccdd","layers":[
			{"layer_id":"l1","kind":"tiled","blocks":[
				{"block_id":"block:b-claude","label":"auth fix","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"},
				{"block_id":"block:b-codex","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"},
				{"block_id":"block:b-browser","label":"docs","creator_name":"com.superlogical.browser","flavor":"com.superlogical.browser.page","host_id":"host-local-1"},
				{"block_id":"block:b-remote","label":"gpu","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-remote-2"}
			]},
			{"layer_id":"l2","kind":"floating","blocks":[
				{"block_id":"block:b-untrusted","label":"untrusted","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"}
			]}
		]},
		{"window_id":"w2","label":"agents","layers":[
			{"layer_id":"l3","kind":"tiled","blocks":[
				{"block_id":"block:b-node-gemini","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"},
				{"block_id":"block:b-ancestor-claude","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"},
				{"block_id":"block:b-pi","label":"pi-pane","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-local-1"}
			]}
		]}
	]}`

	// Session 2: local OSC 7 URL with %20 spaces + remote OSC 7 URL skipped + partial failure.
	m.replies["session inspect session:s2 --json"] = `{"session_id":"session:s2","label":"my project","windows":[
		{"window_id":"w3","label":"Window 11223344","layers":[
			{"layer_id":"l4","kind":"tiled","blocks":[
				{"block_id":"block:b-osc7-local","label":"dev server","creator_name":"com.superlogical.terminal","host_id":"host-local-1"},
				{"block_id":"block:b-osc7-remote","label":"ssh box","creator_name":"com.superlogical.terminal","host_id":"host-local-1"},
				{"block_id":"block:b-opencode","label":"shell","creator_name":"com.superlogical.terminal","host_id":"host-local-1"}
			]}
		]}
	]}`

	// b-claude: symlinked version binary + trusted chosen resume record with secrets in env/reported_command
	m.replies["block call -b block:b-claude process"] = fmt.tprintf(`{{"foreground":{{"pid":10,"user_id":501,"name":"2.1.352","invoked_path":"%s/.local/bin/claude","path":"%s/.local/share/claude/versions/2.1.352","cwd":"%s/code/app/sub"}},"home":"%s","last_exit":null}}`, home, home, home, home)
	m.replies["block call -b block:b-claude pwd"] = fmt.tprintf(`{{"pwd":"%s/code/app/sub"}}`, home)
	m.replies["block call -b block:b-claude program_resume_records"] = fmt.tprintf(`{{"records":[{{"owner":{{"pid":10,"name":"claude"}},"program":"claude","cwd":"%s/code/app/sub","reported_at":"2026-12-10T10:00:00Z","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume","550e8400-e29b-41d4-a716-446655440099","--api-key","secret-cmd-val"],"reported_command":["claude","--secret","reported-secret"],"env":["ANTHROPIC_API_KEY=sk-secret-env"]}}]}}`, home)

	// b-codex: trusted chosen codex resume record
	m.replies["block call -b block:b-codex process"] = fmt.tprintf(`{{"foreground":{{"pid":11,"user_id":501,"name":"codex","cwd":"%s/code/app"}},"home":"%s","last_exit":null}}`, home, home)
	m.replies["block call -b block:b-codex program_resume_records"] = fmt.tprintf(`{{"records":[{{"owner":{{"pid":11,"name":"codex"}},"program":"codex","cwd":"%s/code/app","reported_at":"2026-12-10T10:01:00Z","chosen":true,"trusted":true,"rule":"codex","command":["codex","resume","019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57"]}}]}}`, home)

	// b-untrusted: untrusted resume record MUST NOT leak its resume ID; falls back to process agent detection.
	m.replies["block call -b block:b-untrusted process"] = fmt.tprintf(`{{"foreground":{{"pid":12,"user_id":501,"name":"claude","cwd":"%s/code/app"}},"home":"%s","last_exit":null}}`, home, home)
	m.replies["block call -b block:b-untrusted program_resume_records"] = fmt.tprintf(`{{"records":[{{"owner":{{"pid":12,"name":"claude"}},"program":"claude","cwd":"%s/code/app","reported_at":"2026-12-10T10:02:00Z","chosen":true,"trusted":false,"untrusted_reason":"flag_not_listed","command":["claude","--resume","aaaaaaaa-bbbb-4ccc-dddd-eeeeeeeeeeee"]}}]}}`, home)

	// b-node-gemini: node script wrapper detection, no resume records
	m.replies["block call -b block:b-node-gemini process"] = fmt.tprintf(`{{"foreground":{{"pid":13,"user_id":501,"name":"node","script":"/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js","cwd":"%s/code/app"}},"home":"%s","last_exit":null}}`, home, home)
	m.replies["block call -b block:b-node-gemini program_resume_records"] = `{"records":[]}`

	// b-ancestor-claude: foreground is `git`, ancestor is `claude`
	m.replies["block call -b block:b-ancestor-claude process"] = fmt.tprintf(`{{"foreground":{{"pid":14,"user_id":501,"name":"git","cwd":"%s/code/app"}},"ancestors":[{{"pid":13,"user_id":501,"name":"claude","cwd":"%s/code/app"}}],"home":"%s","last_exit":null}}`, home, home, home)

	// b-pi: trusted chosen Pi resume record with session path
	pi_sess := fmt.tprintf("%s/.pi/agent/sessions/s-123.jsonl", home)
	m.replies["block call -b block:b-pi process"] = fmt.tprintf(`{{"foreground":{{"pid":15,"user_id":501,"name":"node","script":"/opt/homebrew/bin/pi","cwd":"%s/code/app"}},"home":"%s","last_exit":null}}`, home, home)
	m.replies["block call -b block:b-pi program_resume_records"] = fmt.tprintf(`{{"records":[{{"owner":{{"pid":15,"name":"node"}},"program":"pi","cwd":"%s/code/app","reported_at":"2026-12-10T10:03:00Z","chosen":true,"trusted":true,"rule":"pi","command":["pi","--session","%s"]}}]}}`, home, pi_sess)

	// b-osc7-local: process fails (partial data!), pwd has file://localhost/... with %20 -> plain shell
	m.replies["block call -b block:b-osc7-local pwd"] = fmt.tprintf(`{{"pwd":"file://localhost%s/code/my%%20project"}}`, home)

	// b-osc7-remote: process fails, pwd points to a remote host -> MUST be skipped
	m.replies["block call -b block:b-osc7-remote pwd"] = `{"pwd":"file://remote-prod-box/srv/app"}`

	// b-opencode: trusted opencode --session with valid id
	m.replies["block call -b block:b-opencode process"] = fmt.tprintf(`{{"foreground":{{"pid":16,"user_id":501,"name":"opencode","cwd":"%s/code/app"}},"home":"%s","last_exit":null}}`, home, home)
	m.replies["block call -b block:b-opencode program_resume_records"] = fmt.tprintf(`{{"records":[{{"owner":{{"pid":16,"name":"opencode"}},"program":"opencode","cwd":"%s/code/app","reported_at":"2026-12-10T10:04:00Z","chosen":true,"trusted":true,"rule":"opencode","command":["opencode","--session","ses_abc123"]}}]}}`, home)

	plan: Wl_Plan
	defer wl_plan_destroy(&plan)
	wl_scan_rex_with_runner(&plan, home, wl_rex_mock_runner, &m)

	testing.expect_value(t, plan.rex_sessions, 2)
	// Kept: b-claude, b-codex, b-untrusted, b-node-gemini, b-ancestor-claude, b-pi, b-osc7-local, b-opencode (8)
	// Skipped: b-browser (non-terminal), b-remote (host_id mismatch), b-osc7-remote (remote file:// host)
	testing.expect_value(t, len(plan.rex), 8)

	by_id := make(map[string]Wl_Rex_Pane, 16, context.temp_allocator)
	for r in plan.rex do by_id[r.block_id] = r

	// Verify skipped blocks
	_, has_browser := by_id["block:b-browser"]
	_, has_remote := by_id["block:b-remote"]
	_, has_osc7_rem := by_id["block:b-osc7-remote"]
	testing.expect(t, !has_browser, "non-terminal block skipped")
	testing.expect(t, !has_remote, "remote host_id block skipped")
	testing.expect(t, !has_osc7_rem, "remote OSC 7 block skipped")

	// Verify Claude pane: git root resolved, cwd preserved, resume_id extracted, stable server_id
	cl := by_id["block:b-claude"]
	testing.expect_value(t, cl.server_id, "host-local-1")
	testing.expect_value(t, cl.agent, "claude")
	testing.expect_value(t, cl.resume_id, "550e8400-e29b-41d4-a716-446655440099")
	testing.expect_value(t, cl.cwd, fmt.tprintf("%s/code/app/sub", home))
	testing.expect_value(t, cl.project_path, fmt.tprintf("%s/code/app", home))

	// Verify Codex pane
	cx := by_id["block:b-codex"]
	testing.expect_value(t, cx.agent, "codex")
	testing.expect_value(t, cx.resume_id, "019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57")

	// Verify untrusted resume record does NOT expose resume_id
	un := by_id["block:b-untrusted"]
	testing.expect_value(t, un.agent, "claude")
	testing.expect_value(t, un.resume_id, "")

	// Verify node wrapper & ancestor detection
	testing.expect_value(t, by_id["block:b-node-gemini"].agent, "gemini")
	testing.expect_value(t, by_id["block:b-ancestor-claude"].agent, "claude")

	// Verify Pi & OpenCode
	testing.expect_value(t, by_id["block:b-pi"].agent, "pi")
	testing.expect_value(t, by_id["block:b-pi"].resume_id, pi_sess)
	testing.expect_value(t, by_id["block:b-opencode"].agent, "opencode")
	testing.expect_value(t, by_id["block:b-opencode"].resume_id, "ses_abc123")

	// Verify local OSC 7 %20 decode + plain shell
	sh := by_id["block:b-osc7-local"]
	testing.expect_value(t, sh.agent, "")
	testing.expect_value(t, sh.cwd, fmt.tprintf("%s/code/my project", home))

	// Verify secrets from env/reported_command/extra args NEVER appear in persisted d1_rows JSON
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := test_home_save()
	defer test_home_restore(saved)
	wl_test_app(home)
	defer d1_rows_destroy(&g_app.d1_rows)
	scan := wl_rex_as_scan(&plan)
	defer diri1_scan_destroy(&scan)
	added := apply_diri1_migration_scan(&g_app, &scan)
	testing.expect_value(t, added, 8)
	persisted := d1_rows_json(&g_app.d1_rows)
	testing.expect(t, !strings.contains(persisted, "sk-secret-env"), "env secret never persisted")
	testing.expect(t, !strings.contains(persisted, "reported-secret"), "reported_command secret never persisted")
	testing.expect(t, !strings.contains(persisted, "secret-cmd-val"), "raw command secret never persisted")
	testing.expect(t, strings.contains(persisted, "550e8400-e29b-41d4-a716-446655440099"), "validated Claude resume id persisted")
	testing.expect(t, strings.contains(persisted, "019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57"), "validated Codex resume id persisted")
}

@(test)
wl_test_rex_dedup_moves_renames_and_same_dir :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := test_home_save()
	defer test_home_restore(saved)
	home := wl_rex_clean_test_home("rex-dedup")
	defer { wl_remove_tree(home); delete(home) }
	wl_mkdir_all(fmt.tprintf("%s/code/api", home))
	wl_test_app(home)
	defer d1_rows_destroy(&g_app.d1_rows)

	// Two distinct shell panes in the EXACT SAME directory with identical labels.
	p1: Wl_Plan
	defer wl_plan_destroy(&p1)
	cwd := fmt.tprintf("%s/code/api", home)
	append(&p1.rex, Wl_Rex_Pane{
		server_id = strings.clone("host-A"), block_id = strings.clone("block:0001"),
		session_id = strings.clone("session:s1"), session_label = strings.clone("api"),
		window_label = strings.clone("Window 11111111"), block_label = strings.clone("shell"),
		cwd = strings.clone(cwd), project_path = strings.clone(cwd),
	})
	append(&p1.rex, Wl_Rex_Pane{
		server_id = strings.clone("host-A"), block_id = strings.clone("block:0002"),
		session_id = strings.clone("session:s1"), session_label = strings.clone("api"),
		window_label = strings.clone("Window 11111111"), block_label = strings.clone("shell"),
		cwd = strings.clone(cwd), project_path = strings.clone(cwd),
	})
	s1 := wl_rex_as_scan(&p1)
	defer diri1_scan_destroy(&s1)
	testing.expect_value(t, apply_diri1_migration_scan(&g_app, &s1), 2)
	testing.expect_value(t, g_app.agent_count, 2)

	// Repeat import of the exact same panes -> 0 duplicates.
	s1_again := wl_rex_as_scan(&p1)
	defer diri1_scan_destroy(&s1_again)
	testing.expect_value(t, apply_diri1_migration_scan(&g_app, &s1_again), 0)
	testing.expect_value(t, g_app.agent_count, 2)

	// Move block:0001 to a different session and window AND rename it -> still 0 duplicates, title updates!
	p2: Wl_Plan
	defer wl_plan_destroy(&p2)
	append(&p2.rex, Wl_Rex_Pane{
		server_id = strings.clone("host-A"), block_id = strings.clone("block:0001"),
		session_id = strings.clone("session:s99"), session_label = strings.clone("ops"),
		window_label = strings.clone("deploy"), block_label = strings.clone("watcher"),
		cwd = strings.clone(cwd), project_path = strings.clone(cwd),
	})
	// Also discover a brand-new 3rd pane in the same dir on a subsequent launch.
	append(&p2.rex, Wl_Rex_Pane{
		server_id = strings.clone("host-A"), block_id = strings.clone("block:0003"),
		session_id = strings.clone("session:s99"), session_label = strings.clone("ops"),
		window_label = strings.clone("Window 22222222"), block_label = strings.clone("logs"),
		cwd = strings.clone(cwd), project_path = strings.clone(cwd),
	})
	s2 := wl_rex_as_scan(&p2)
	defer diri1_scan_destroy(&s2)
	testing.expect_value(t, apply_diri1_migration_scan(&g_app, &s2), 1)
	testing.expect_value(t, g_app.agent_count, 3)

	// Verify server_id participates in source_id deduplication.
	a_pane := Wl_Rex_Pane{server_id = "host-A", block_id = "block:0001"}
	b_pane := Wl_Rex_Pane{server_id = "host-B", block_id = "block:0001"}
	id_a := wl_rex_source_id(&a_pane)
	id_b := wl_rex_source_id(&b_pane)
	defer { delete(id_a); delete(id_b) }
	testing.expect(t, id_a != id_b, "different servers produce distinct source IDs")
	testing.expect(t, strings.has_prefix(id_a, "rex:"), "rex source_id prefix")
}

@(test)
wl_test_rex_unavailable_empty_and_malformed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := wl_test_home("rex-unavail")
	defer { wl_remove_tree(home); delete(home) }

	// 1. Unavailable server (runner returns false)
	m1 := Wl_Rex_Mock_Map{replies = make(map[string]string)}
	defer delete(m1.replies)
	p1: Wl_Plan
	defer wl_plan_destroy(&p1)
	wl_scan_rex_with_runner(&p1, home, wl_rex_mock_runner, &m1)
	testing.expect(t, !wl_plan_found(&p1, .Rex))
	testing.expect_value(t, m1.calls, 1) // stopped immediately after ls failed

	// 2. Empty server (0 sessions)
	m2 := Wl_Rex_Mock_Map{replies = make(map[string]string)}
	defer delete(m2.replies)
	m2.replies["ls --json"] = `{"sessions":[]}`
	p2: Wl_Plan
	defer wl_plan_destroy(&p2)
	wl_scan_rex_with_runner(&p2, home, wl_rex_mock_runner, &m2)
	testing.expect(t, !wl_plan_found(&p2, .Rex))
	testing.expect_value(t, m2.calls, 1)

	// 3. Malformed JSON
	m3 := Wl_Rex_Mock_Map{replies = make(map[string]string)}
	defer delete(m3.replies)
	m3.replies["ls --json"] = `{not valid json`
	p3: Wl_Plan
	defer wl_plan_destroy(&p3)
	wl_scan_rex_with_runner(&p3, home, wl_rex_mock_runner, &m3)
	testing.expect(t, !wl_plan_found(&p3, .Rex))

	// 4. Real wl_scan_rex against empty scratch HOME (no running Rex server for this HOME)
	p4: Wl_Plan
	defer wl_plan_destroy(&p4)
	wl_scan_rex(&p4, home)
	testing.expect(t, !wl_plan_found(&p4, .Rex))
}

@(test)
wl_test_rex_resume_id_validation_and_labels :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Unsafe resume IDs (flag injection, shell metacharacters, path traversal) are rejected.
	bad_cases := []string{
		`{"records":[{"owner":{"pid":1,"name":"claude"},"program":"claude","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume","--evil-flag"]}]}`,
		`{"records":[{"owner":{"pid":1,"name":"claude"},"program":"claude","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume","abc;rm -rf /"]}]}`,
		`{"records":[{"owner":{"pid":1,"name":"codex"},"program":"codex","chosen":true,"trusted":true,"rule":"codex","command":["codex","resume","--last"]}]}`,
		`{"records":[{"owner":{"pid":1,"name":"pi"},"program":"pi","chosen":true,"trusted":true,"rule":"pi","command":["pi","--session","/tmp/../etc/passwd"]}]}`,
		`{"records":[{"owner":{"pid":1,"name":"claude"},"program":"claude","chosen":false,"trusted":true,"rule":"claude","command":["claude","--resume","550e8400-e29b-41d4-a716-446655440000"]}]}`,
	}
	for raw in bad_cases {
		_, rid, _ := wl_rex_parse_resume_records(transmute([]byte)raw)
		testing.expect_value(t, rid, "")
	}

	// Valid resume IDs across supported agents.
	good_cases := [][3]string{
		{`{"records":[{"owner":{"pid":1,"name":"claude"},"program":"claude","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume=550e8400-e29b-41d4-a716-446655440000"]}]}`, "claude", "550e8400-e29b-41d4-a716-446655440000"},
		{`{"records":[{"owner":{"pid":1,"name":"gemini"},"program":"gemini","chosen":true,"trusted":true,"rule":"gemini","command":["gemini","--resume","gem-session-42"]}]}`, "gemini", "gem-session-42"},
		{`{"records":[{"owner":{"pid":1,"name":"copilot"},"program":"copilot","chosen":true,"trusted":true,"rule":"copilot","command":["copilot","--resume","cop-1234"]}]}`, "copilot", "cop-1234"},
		{`{"records":[{"owner":{"pid":1,"name":"codex"},"program":"codex","chosen":true,"trusted":true,"rule":"codex","command":["codex","--model","o3","resume","019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57"]}]}`, "codex", "019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57"},
	}
	for c in good_cases {
		ag, rid, _ := wl_rex_parse_resume_records(transmute([]byte)c[0])
		testing.expect_value(t, ag, c[1])
		testing.expect_value(t, rid, c[2])
	}

	// Label preservation: drops default "Window <hex>" and "shell", avoids repeating project basename.
	p_custom := Wl_Rex_Pane{session_label = "api", window_label = "Window e7c6b3b9", block_label = "auth refactor", project_path = "/w/api", cwd = "/w/api"}
	testing.expect_value(t, wl_rex_pane_title(&p_custom, .Claude), "auth refactor")

	p_win := Wl_Rex_Pane{session_label = "website-dev", window_label = "tests", block_label = "shell", project_path = "/w/website", cwd = "/w/website"}
	testing.expect_value(t, wl_rex_pane_title(&p_win, .Codex), "website-dev / tests")

	p_default_agent := Wl_Rex_Pane{session_label = "api", window_label = "Window 11223344", block_label = "shell", project_path = "/w/api", cwd = "/w/api"}
	testing.expect_value(t, wl_rex_pane_title(&p_default_agent, .Claude), "Claude Code")

	// Singularization check for EN/ES count formatting.
	saved_loc := wl.choices.locale
	defer { wl.choices.locale = saved_loc }
	wl.choices.locale = .EN
	testing.expect_value(t, wl_singular_ones(fmt.tprintf(wl_t(.Rex_Detail), 1, 1)), "1 pane in 1 session")
	testing.expect_value(t, wl_singular_ones(fmt.tprintf(wl_t(.Rex_Detail), 3, 2)), "3 panes in 2 sessions")
	wl.choices.locale = .ES
	testing.expect_value(t, wl_singular_ones(fmt.tprintf(wl_t(.Rex_Detail), 1, 1)), "1 panel en 1 sesión")
}

@(test)
wl_test_rex_preference_toggle :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		saved := test_home_save()
		defer test_home_restore(saved)
		defer welcome_release()
		home := wl_rex_clean_test_home("rex-pref")
		defer { wl_remove_tree(home); delete(home) }
		wl_make_fixture(home)
		os.remove(wl_rex_on_path())
		defer os.remove(wl_rex_on_path())

		// Unticking Rex does not import Rex panes and leaves rex_import_on absent.
		wl_test_app(home)
		defer d1_rows_destroy(&g_app.d1_rows)
		welcome_open(&g_app, false)
		testing.expect(t, wl_plan_found(&wl.plan, .Rex))
		wl.choices.import_on[.Diri1] = false
		wl.choices.import_on[.History] = false
		wl.choices.import_on[.Herdr] = false
		wl.choices.import_on[.Rex] = false
		wl_done()
		testing.expect(t, !os.exists(wl_rex_on_path()), "unticked Rex does not enable launch import")
		for ai in 0 ..< g_app.agent_count {
			testing.expect(t, !strings.has_prefix(row_diri1_source(&g_app.agents[ai]), "rex:"))
		}

		// Re-opening Welcome and leaving Rex ticked enables launch import and imports the 3 panes.
		welcome_open(&g_app, true)
		wl.choices.import_on[.Diri1] = false
		wl.choices.import_on[.History] = false
		wl.choices.import_on[.Herdr] = false
		wl_done()
		testing.expect(t, os.exists(wl_rex_on_path()), "ticked Rex enables launch import")
		rex_n := 0
		for ai in 0 ..< g_app.agent_count {
			if strings.has_prefix(row_diri1_source(&g_app.agents[ai]), "rex:") do rex_n += 1
		}
		testing.expect_value(t, rex_n, 3)

		// Unticking again removes rex_import_on.
		welcome_open(&g_app, true)
		wl.choices.import_on[.Diri1] = false
		wl.choices.import_on[.History] = false
		wl.choices.import_on[.Herdr] = false
		wl.choices.import_on[.Rex] = false
		wl_done()
		testing.expect(t, !os.exists(wl_rex_on_path()), "unticking Rex removes marker")
		os.remove(wl_diri1_off_path())
		os.remove(wl_herdr_on_path())
	}
}

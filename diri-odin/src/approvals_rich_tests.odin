package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_approval_rich_preview_and_wire_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	parse :: proc(s: string) -> json.Object {
		v, _ := json.parse_string(s, allocator = context.temp_allocator)
		return v.(json.Object)
	}

	// Edit produces a unified diff preview + file path.
	edit_in := parse(`{"file_path":"/repo/src/work_log.odin","old_string":"a\nb\nc\nd","new_string":"a\nB1\nB2\nc\nd"}`)
	ep, epath := approval_build_preview("Edit", edit_in)
	testing.expect_value(t, epath, "/repo/src/work_log.odin")
	testing.expect(t, strings.contains(ep, "-b"), ep)
	testing.expect(t, strings.contains(ep, "+B1"), ep)
	testing.expect(t, strings.contains(ep, "+B2"), ep)

	// Write produces an all-add unified diff.
	wr_in := parse(`{"file_path":"/repo/src/new.odin","content":"package diri\n\nfoo :: proc() {}\n"}`)
	wp, wpath := approval_build_preview("Write", wr_in)
	testing.expect_value(t, wpath, "/repo/src/new.odin")
	testing.expect(t, strings.has_prefix(wp, "@@ -0,0 +1,"), wp)
	testing.expect(t, strings.contains(wp, "+package diri"), wp)

	// Bash preserves full multiline command.
	bash_in := parse(`{"command":"set -e\ncargo test\n./build.sh"}`)
	bp, _ := approval_build_preview("Bash", bash_in)
	testing.expect_value(t, bp, "set -e\ncargo test\n./build.sh")

	// MCP / other tool produces pretty JSON.
	mcp_in := parse(`{"channel":"eng","text":"deploy complete"}`)
	mp, _ := approval_build_preview("mcp__slack__post_message", mcp_in)
	testing.expect(t, strings.contains(mp, "\n"), mp)
	testing.expect(t, strings.contains(mp, `"channel"`), mp)

	// Wire roundtrip includes preview + preview_path even when for_clients = true (while omitting raw input).
	th := Store_Thread{id = strings.clone("t-ap-wire")}
	defer store_thread_destroy(&th)
	append(&th.tool_approvals, Tool_Approval{
		id           = strings.clone("req-1"),
		tool         = strings.clone("Edit"),
		title        = strings.clone("Edit work_log.odin"),
		detail       = strings.clone("/repo/src/work_log.odin  +2 −1"),
		preview      = strings.clone(ep),
		preview_path = strings.clone(epath),
		input        = strings.clone(`{"secret":"daemon-only"}`),
		msg_idx      = 1,
	})
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	strings.write_string(&sb, `"id":"t-ap-wire"`)
	approvals_write_thread_json(&sb, &th, for_clients = true)
	strings.write_byte(&sb, '}')
	js := strings.to_string(sb)
	testing.expect(t, !strings.contains(js, "daemon-only"), "raw input stays daemon-only")
	testing.expect(t, strings.contains(js, `"preview":`), "preview sent to clients")
	testing.expect(t, strings.contains(js, `"preview_path":`), "preview_path sent to clients")

	v, err := json.parse_string(js, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	th2: Store_Thread
	defer store_thread_destroy(&th2)
	approvals_parse_thread_json(v.(json.Object), &th2)
	testing.expect_value(t, len(th2.tool_approvals), 1)
	if len(th2.tool_approvals) == 1 {
		testing.expect_value(t, th2.tool_approvals[0].preview, ep)
		testing.expect_value(t, th2.tool_approvals[0].preview_path, epath)
	}
}

@(test)
test_approval_deny_records_inspectable_timeline_detail :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tid := "t-ap-deny-log"
	defer tool_details_clear_thread(tid)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	append(&d.state.threads, Store_Thread{id = strings.clone(tid), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("update config")})
	append(&th.messages, Store_Message{from_user = false, text = strings.clone("")})
	append(&th.tool_approvals, Tool_Approval{
		id           = strings.clone("req-deny-1"),
		tool_use_id  = strings.clone("tu-edit-99"),
		tool         = strings.clone("Edit"),
		title        = strings.clone("Edit config.odin"),
		detail       = strings.clone("/repo/src/config.odin  +1 −1"),
		preview      = strings.clone("@@ -1,2 +1,2 @@\n-timeout = 5\n+timeout = 999"),
		preview_path = strings.clone("/repo/src/config.odin"),
		msg_idx      = 1,
	})

	approvals_settle(&d, th, 0, .Deny, "Keep timeout under 30s")

	msg := &th.messages[1]
	testing.expect_value(t, len(msg.asked), 1)
	if len(msg.asked) == 1 {
		testing.expect(t, msg.asked[0].denied)
		testing.expect_value(t, msg.asked[0].answer, "Denied: Keep timeout under 30s")
	}
	testing.expect_value(t, len(msg.steps), 1)
	if len(msg.steps) == 1 {
		testing.expect_value(t, msg.steps[0], "Denied: Edit config.odin")
		testing.expect_value(t, msg.step_meta[0].status, Step_Status.Denied)
		det, ok := tool_detail_get(tid, 1, 0)
		testing.expect(t, ok, "denied approval recorded as inspectable Tool_Detail")
		testing.expect_value(t, det.status, Step_Status.Denied)
		testing.expect(t, strings.contains(det.diff_text, "+timeout = 999"), det.diff_text)
		testing.expect_value(t, det.output, "Denied: Keep timeout under 30s")
	}
}

@(test)
test_approval_card_preview_expand_height :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 12 {
		if i > 1 do strings.write_byte(&sb, '\n')
		fmt.sbprintf(&sb, "echo step_%d", i)
	}
	opts := [2]FF_Ask_Option{{title = "Allow once"}, {title = "Deny"}}
	spec := FF_Ask_Spec{
		title            = "Run a command",
		preview_kind     = .Code,
		preview_text     = strings.to_string(sb),
		preview_lang     = .Shell,
		preview_prefix   = "$ ",
		preview_expanded = false,
		options          = opts[:],
	}
	h_collapsed := ff_ask_card_height(&spec, 640)
	spec.preview_expanded = true
	h_expanded := ff_ask_card_height(&spec, 640)
	testing.expect(t, h_expanded > h_collapsed + 80.0, "expanding code preview grows approval card height")
}

// Headless Metal Retina captures:
//   odin test src ... -define:APPR_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=test_approval_rich_png
APPR_PNG_OUT :: #config(APPR_PNG_OUT, "")

@(test)
test_approval_rich_png :: proc(t: ^testing.T) {
	when APPR_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	wl_mkdir_all(APPR_PNG_OUT)
	home := fmt.aprintf("%s/home", APPR_PNG_OUT)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	W, H :: f32(1280), f32(860)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())

	cwd := fmt.tprintf("%s/dirijor", home)
	st := &g_app.client.state
	clear(&st.groups)
	clear(&st.threads)
	append(&st.groups, Store_Group{name = strings.clone("dirijor"), path = strings.clone(cwd)})

	// Thread 0: Edit approval card with inline syntax-highlighted unified diff + prior denied approval row
	t0 := Store_Thread{
		id         = strings.clone("t-appr-edit"),
		title      = strings.clone("Rich Edit diff approval & audit trail"),
		group_idx  = 0,
		model_id   = strings.clone("claude-sonnet-4-6"),
		cwd        = strings.clone(cwd),
		running    = true,
		perm_mode  = .Ask,
		updated_at = 1_800_000_500,
	}
	append(&t0.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Tighten the retry backoff cap in tool_details.odin and run the build."),
	})
	m0 := Store_Message{
		from_user          = false,
		model_id           = strings.clone("claude-sonnet-4-6"),
		started_at         = 1_800_000_480,
		steps_user_toggled = true,
		steps_expanded     = true,
		text               = strings.clone(""),
	}
	append(&m0.steps,
		strings.clone("Read src/tool_details.odin"),
		strings.clone("Denied: Run rm -rf build/cache"),
	)
	append(&m0.step_meta,
		Step_Meta{kind = .Read, status = .Done},
		Step_Meta{kind = .Command, status = .Denied},
	)
	append(&m0.asked, Message_Ask_Answer{
		header   = strings.clone("Run rm -rf build/cache"),
		question = strings.clone("rm -rf build/cache"),
		answer   = strings.clone("Denied: keep the incremental cache"),
		denied   = true,
	})
	append(&t0.messages, m0)
	append(&t0.tool_approvals, Tool_Approval{
		id           = strings.clone("appr-edit-1"),
		tool         = strings.clone("Edit"),
		title        = strings.clone("Edit tool_details.odin"),
		detail       = strings.clone(fmt.tprintf("%s/src/tool_details.odin  +4 −2", cwd)),
		reason       = strings.clone("Cap sidecar retry delay to 500ms so offline saves never stall."),
		rule_label   = strings.clone("Always allow edits"),
		preview_path = strings.clone(fmt.tprintf("%s/src/tool_details.odin", cwd)),
		preview      = strings.clone("@@ -42,6 +42,8 @@\n retry_delay_ms :: proc(attempt: int) -> int {\n-    return attempt * 1000\n-    // unbounded linear wait\n+    if attempt <= 0 do return 50\n+    delay := attempt * 125\n+    return min(delay, 500)\n }\n"),
		msg_idx      = 1,
	})
	append(&t0.tool_approvals, Tool_Approval{
		id     = strings.clone("appr-bash-2"),
		tool   = strings.clone("Bash"),
		title  = strings.clone("Run a command"),
		detail = strings.clone("./build.sh"),
	})
	append(&st.threads, t0)

	// Thread 1: Multi-line Bash command approval card with expandable shell preview
	t1 := Store_Thread{
		id         = strings.clone("t-appr-bash"),
		title      = strings.clone("Expandable Bash approval card"),
		group_idx  = 0,
		model_id   = strings.clone("claude-sonnet-4-6"),
		cwd        = strings.clone(cwd),
		running    = true,
		perm_mode  = .Ask,
		updated_at = 1_800_000_400,
	}
	append(&t1.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Run the cross-platform verification script across macOS, Linux, and Windows targets."),
	})
	append(&t1.messages, Store_Message{
		from_user  = false,
		model_id   = strings.clone("claude-sonnet-4-6"),
		started_at = 1_800_000_390,
		text       = strings.clone(""),
	})
	append(&t1.tool_approvals, Tool_Approval{
		id         = strings.clone("appr-bash-multi"),
		tool       = strings.clone("Bash"),
		title      = strings.clone("Run a command"),
		detail     = strings.clone("set -euo pipefail"),
		reason     = strings.clone("Verify all three platform targets and run the contributor checks."),
		rule_label = strings.clone("Always allow ./build.sh"),
		preview    = strings.clone("set -euo pipefail\ncd diri-odin\n./build.sh\nodin check src -target:linux_amd64 -no-entry-point\nodin check src -target:windows_amd64 -no-entry-point\ncd ..\n./scripts/check.sh\necho \"All checks green\""),
		msg_idx    = 1,
	})
	append(&st.threads, t1)

	// Thread 2: Codex in Auto ("Approve for me"): its reviewer blocked a command; the card offers a retry.
	t2 := Store_Thread{
		id         = strings.clone("t-appr-guardian"),
		title      = strings.clone("Clean rebuild"),
		group_idx  = 0,
		model_id   = strings.clone("gpt-6.2-sol"),
		cwd        = strings.clone(cwd),
		perm_mode  = .Auto,
		updated_at = 1_800_000_300,
	}
	append(&t2.messages, Store_Message{from_user = true, text = strings.clone("Do a clean rebuild and run the tests.")})
	m2 := Store_Message{
		model_id           = strings.clone("gpt-6.2-sol"),
		started_at         = 1_800_000_280,
		steps_user_toggled = true,
		steps_expanded     = true,
		text               = strings.clone("Auto-review blocked `rm -rf build`, so the old build is still there. Allow it and I'll try again, or I can run `make clean` instead."),
	}
	append(&m2.steps, strings.clone("Read build.sh"), strings.clone("Denied: Run rm -rf build"))
	append(&m2.step_meta, Step_Meta{kind = .Read, status = .Done}, Step_Meta{kind = .Command, status = .Denied})
	append(&t2.messages, m2)
	append(&t2.tool_approvals, Tool_Approval{
		id      = strings.clone("codex-1"),
		tool    = strings.clone("Bash"),
		title   = strings.clone("Run a command"),
		detail  = strings.clone("rm -rf build"),
		reason  = strings.clone("Blocked: Deletes the build folder, which the task did not ask for."),
		preview = strings.clone("rm -rf build"),
		msg_idx = 1,
		acp     = true,
	})
	append(&st.threads, t2)

	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)

	render_shot :: proc(t: ^testing.T, quads: [^]Quad, qcap: i32, name: string, dark: bool) {
		g_app.dark_mode = dark
		qc: i32
		bg: [4]f32
		dk: bool
		ime: [4]f32
		for _ in 0 ..< 6 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, W, H, 1.0 / 60.0, quads, qcap, &qc, &bg, &dk, &ime)
		}
		bg[3] = 1
		path := fmt.tprintf("%s/%s.png", APPR_PNG_OUT, name)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, W, H, &bg[0]), path)
	}

	select_agent(&g_app, 0)
	g_perm_ui.preview_expanded = false
	render_shot(t, quads, qcap, "01-approval-edit-diff-dark", true)
	render_shot(t, quads, qcap, "02-approval-edit-diff-light", false)

	select_agent(&g_app, 1)
	g_perm_ui.preview_expanded = false
	render_shot(t, quads, qcap, "03-approval-bash-preview-dark", true)
	render_shot(t, quads, qcap, "04-approval-bash-preview-light", false)

	select_agent(&g_app, 2)
	g_perm_ui.preview_expanded = false
	render_shot(t, quads, qcap, "05-codex-blocked-dark", true)
	render_shot(t, quads, qcap, "06-codex-blocked-light", false)
}

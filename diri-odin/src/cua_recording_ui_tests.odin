package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Regression and visual verification tests for the CUA recording inline chat card and modal:
// - Long summaries must advance the sidebar y-cursor by their full wrapped height (no overlap).
// - Modal card surface must be opaque (alpha == 1.0) across light, dark, and tinted themes so
//   chat text behind the modal never bleeds through.
// - Scrolled-out sidebar items must not intercept clicks outside the sidebar viewport.
// - Optional DIRI_REC_MODAL_PNG=<dir> writes headless Metal stills for visual inspection.

@(private = "file")
RT_W :: f32(1240)
@(private = "file")
RT_H :: f32(780)

@(private = "file")
rt_reset_cache :: proc() {
	for i in 0 ..< g_cua_rec_cache.count {
		cua_rec_free_manifest(&g_cua_rec_cache.entries[i])
	}
	g_cua_rec_cache = {}
}

@(private = "file")
rt_long_summary :: proc() -> string {
	return "Full Navigation QA on alpha.anara.com across all 7 owned areas (Sidebar, Home, Tabs/Split, Side Preview, Floating Panels, Keyboard Shortcuts, App Banners). Found 8 real bugs: systemic Escape double-dismiss across Guide/Find/Library-selection + Side Preview (confirmed by duplicate Escape hotkey console warning), Side Preview completely occluding main-pane Chat when right Chat panel is open, 4-column Library crush (~45px sliver), Settings > Back to app jumping to stale PDF + resetting document.title, Sidebar Chats tab missing ARIA roles (0/30+ chats in accessibility tree), Workspace menu staying stuck open across Cmd+Shift+O after clicking Trash, duplicate Mod+F & 3-panel layout warnings, and a Plate chat-composer removeChild crash. Also confirmed alpha.anara.com replaces Dockview tabs/floating panels with single-pane + Chat sidebar (⌘J) + URL-driven Side Preview (?preview=), and omits the Support > Keyboard shortcuts drawer."
}

@(private = "file")
rt_manifest_json :: proc(rec_id, poster, video, summary: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"id":`)
	json_write_str(&b, rec_id)
	strings.write_string(&b, `,"title":"Anara Alpha — Full Navigation QA","summary":`)
	json_write_str(&b, summary)
	strings.write_string(&b, `,"duration_ms":559810,"width":1280,"height":720,"passed":1,"failed":6,"video":`)
	json_write_str(&b, video)
	strings.write_string(&b, `,"poster":`)
	json_write_str(&b, poster)
	strings.write_string(&b, `,"chapters":[`)
	strings.write_string(&b, `{"title":"1. Sidebar — Tabs, Create & Workspace Menus","start_ms":0,"end_ms":95550,"status":"passed","checks":[`)
	strings.write_string(&b, `{"label":"Sidebar Chats tab switches and lists chats","at_ms":703,"status":"info"},`)
	strings.write_string(&b, `{"label":"Create (New) menu opens all 8 actions and closes on Escape","at_ms":1618,"status":"passed"},`)
	strings.write_string(&b, `{"label":"Workspace menu opens with Admin mode, Switch workspace submenu, Trash, Settings, Log out","at_ms":9708,"status":"passed"}]},`)
	strings.write_string(&b, `{"title":"2. Chat Panel Toggle, Library & Home Navigation","start_ms":95550,"end_ms":165363,"status":"failed","checks":[`)
	strings.write_string(&b, `{"label":"Right chat panel closes via header toggle button","at_ms":99026,"status":"failed"},`)
	strings.write_string(&b, `{"label":"Cmd+J closes right chat panel cleanly","at_ms":109208,"status":"passed"},`)
	strings.write_string(&b, `{"label":"Sidebar collapses with Cmd+B and shows Open sidebar button","at_ms":138615,"status":"passed"}]},`)
	strings.write_string(&b, `{"title":"3. Library View, Side Preview & Split View with Chat","start_ms":165363,"end_ms":448331,"status":"failed","checks":[`)
	strings.write_string(&b, `{"label":"BUG: Single Escape press dismisses BOTH selection and Side preview","at_ms":380258,"status":"failed"},`)
	strings.write_string(&b, `{"label":"Side preview Expand promotes document to full page view","at_ms":384032,"status":"passed"}]},`)
	strings.write_string(&b, `{"title":"4. Edge Cases — Pane Collisions & Console Audit","start_ms":448331,"end_ms":559810,"status":"failed","checks":[`)
	strings.write_string(&b, `{"label":"BUG: Workspace menu stays stuck open across navigation","at_ms":550018,"status":"failed"}]}`)
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(private = "file")
rt_state_json :: proc(home, rec_id: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":false,"theme_preset":3,"tint_surfaces":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-rec"}},"groups":[{{"name":"anara","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-rec","group_idx":0,"title":"Full Navigation QA","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Record a video QAing every navigation area on alpha.anara.com including all edge cases and keyboard shortcuts.","steps":[]},`)
	fmt.sbprintf(&b, `{{"from_user":false,"model_id":"claude-opus-5-5","text":"![Anara Alpha — Full Navigation QA](diri-recording://%s)\n\nRan a full live QA pass across all 7 Navigation areas on alpha.anara.com.\n\nRepro A: Open Library, open Side Preview, check a row selection checkbox, press Escape once. Both Side Preview and row selection close together.\n\nRepro B: Open a citation Side Preview next to a Chat, press Option+Space, press Escape once. Both Guide and Side Preview close.","steps":[]}}]}}]}}`, rec_id)
	return strings.to_string(b)
}

@(test)
test_cua_recording_modal_summary_layout_and_opacity :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/rec-modal-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}

	png, has_png := os.lookup_env("DIRI_REC_MODAL_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png && len(png) > 0 do _ = os.make_directory_all(png)

	rec_id := "rec-layout-test"
	rec_dir := fmt.tprintf("%s/.diri-odin/recordings/%s", home, rec_id)
	_ = os.make_directory_all(rec_dir)
	poster := fmt.aprintf("%s/../../docs/images/diri-agent-lineup.png", #directory)
	defer delete(poster)
	if !os.exists(poster) {
		delete(poster)
		poster = strings.clone("")
	}
	video_stub := fmt.tprintf("%s/video.mp4", rec_dir)
	manifest_path := fmt.tprintf("%s/recording.json", rec_dir)
	summary := rt_long_summary()
	if !testing.expect(t, os.write_entire_file(manifest_path, transmute([]u8)rt_manifest_json(rec_id, poster, video_stub, summary)) == nil, "recording manifest written") do return

	os.set_env("HOME", home)
	rt_reset_cache()
	defer {
		if g_cua_rec_modal.open {
			behavior_dismiss_top(&g_app.beh)
			cua_rec_modal_sync_closed(&g_app)
		}
		rt_reset_cache()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	diri_os_wake_owner_only(true)
	state_path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)rt_state_json(home, rec_id)) == nil, "state fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state), "state fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-rec" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless init") do return

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	step := proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32, events: []Event = nil) {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), RT_W, RT_H, 1.0 / 60, quads, qcap, qc, bg, dark, ime)
	}
	shot := proc(png: string, name: string, qc: i32, bg: [4]f32) {
		if len(png) == 0 do return
		p := fmt.tprintf("%s/%s.png", png, name)
		b := bg
		b[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(p, context.temp_allocator), qc, RT_W, RT_H, &b[0])
	}

	for _ in 0 ..< 12 do step(quads, qcap, &qc, &bg, &dark, &ime)
	shot(png, "inline_card", qc, bg)

	// Open the recording modal and settle its entrance animation.
	if !testing.expect(t, cua_rec_modal_open(&g_app, rec_id, RT_W, RT_H), "modal opens") do return
	g_cua_rec_modal.cur_ms = 10000.0
	for _ in 0 ..< 24 do step(quads, qcap, &qc, &bg, &dark, &ime)
	shot(png, "modal_light", qc, bg)

	// 1. Verify the modal background surface is fully opaque (no chat bleed-through).
	dlg := g_cua_rec_modal.dlg_r
	found_modal_bg := false
	for q in quads[:qc] {
		if q.kind == 0 && abs(q.x - dlg.x) < 1.5 && abs(q.y - dlg.y) < 1.5 && abs(q.w - dlg.w) < 1.5 && abs(q.h - dlg.h) < 1.5 {
			found_modal_bg = true
			testing.expectf(t, q.a >= 0.999, "modal surface must be opaque, got alpha=%.3f", q.a)
		}
	}
	testing.expect(t, found_modal_bg, "modal background quad rendered")

	// 2. Verify the first chapter starts strictly below the full wrapped summary (never overlapped).
	side_w := clamp(dlg.w * 0.31, 240.0, 340.0)
	sw := max(80.0, side_w - 32.0)
	lines, sum_h := cua_rec_draw_wrapped_text(nil, summary, 0, 0, sw, 12.0, 16.5, Color{})
	testing.expectf(t, lines > 10, "long summary should wrap past 10 lines (got %d)", lines)
	if testing.expect(t, g_cua_rec_modal.item_n >= 4, "chapter and check hit items registered") {
		expected_min_y := g_cua_rec_modal.sidebar_r.y + 14.0 + 24.0 + sum_h + 12.0 + 10.0 - 0.5
		ch0_y := g_cua_rec_modal.item_hits[0].r.y
		testing.expectf(t, ch0_y >= expected_min_y, "chapter 0 y=%.1f must sit below summary end %.1f (sum_h=%.1f, lines=%d)", ch0_y, expected_min_y, sum_h, lines)
	}

	// 3. Verify scrolling down moves chapters into view and scrolled-out hits cannot hijack header clicks.
	testing.expect(t, g_cua_rec_modal.sidebar_max > 0, "sidebar is scrollable")
	cua_rec_modal_scroll(-10.0)
	step(quads, qcap, &qc, &bg, &dark, &ime)
	shot(png, "modal_scrolled", qc, bg)

	// Scroll far enough that chapter 0 is above sidebar_r.y.
	cua_rec_modal_scroll(-30.0)
	step(quads, qcap, &qc, &bg, &dark, &ime)
	if g_cua_rec_modal.item_n > 0 && g_cua_rec_modal.item_hits[0].r.y < g_cua_rec_modal.sidebar_r.y {
		g_cua_rec_modal.cur_ms = 123456.0
		off_x := g_cua_rec_modal.item_hits[0].r.x + 20.0
		off_y := g_cua_rec_modal.sidebar_r.y - 10.0
		_ = cua_rec_modal_click(&g_app, off_x, off_y)
		testing.expectf(t, abs(g_cua_rec_modal.cur_ms - 123456.0) < 1.0, "click above sidebar viewport must not seek to scrolled-out chapter 0 (cur_ms=%.1f)", g_cua_rec_modal.cur_ms)
	}

	// 4. Verify dark theme opacity and screenshot as well.
	g_cua_rec_modal.sidebar_scroll = 0
	g_cua_rec_modal.cur_ms = 100000.0
	toggle_dark_mode(&g_app)
	defer toggle_dark_mode(&g_app)
	for _ in 0 ..< 12 do step(quads, qcap, &qc, &bg, &dark, &ime)
	shot(png, "modal_dark", qc, bg)
	for q in quads[:qc] {
		if q.kind == 0 && abs(q.x - dlg.x) < 1.5 && abs(q.y - dlg.y) < 1.5 && abs(q.w - dlg.w) < 1.5 && abs(q.h - dlg.h) < 1.5 {
			testing.expectf(t, q.a >= 0.999, "dark modal surface must be opaque, got alpha=%.3f", q.a)
		}
	}

	// 5. Verify extra-long summary (> 40 lines, exceeding draw_text_wrapped's 32-line cap) wraps without truncation.
	huge := strings.concatenate({summary, " ", summary, " ", summary}, context.temp_allocator)
	huge_lines, huge_h := cua_rec_draw_wrapped_text(nil, huge, 0, 0, sw, 12.0, 16.5, Color{})
	testing.expectf(t, huge_lines > 40 && huge_h > 660.0, "huge summary must wrap past 32-line cap (got %d lines, %.1f px)", huge_lines, huge_h)
}

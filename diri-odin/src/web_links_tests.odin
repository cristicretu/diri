package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Links in sent messages through the real app_frame (headless Metal): they are recorded as links,
// the pointer shows it, a click opens the whole address, and none of them moves a line. DIRI_LINKS_PNG=<dir> writes stills.

@(private = "file")
WL_W :: f32(1000)
@(private = "file")
WL_H :: f32(720)

@(private = "file")
WL_PROMPTS := [?]string {
	"https://github.com/orchard/crates/pull/482 can you review this one?",
	"The preview is up (https://preview.orchard.dev/rows?season=autumn), compare it with http://localhost:3000.",
	"@Codex check https://docs.orchard.dev/counting, then fix the totals",
	"See https://example.com/reports/2026/12/deliveries-by-row-and-crate-size-with-a-long-name-that-never-ends/summary?group=week&sort=desc",
}

@(private = "file")
wl_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-links"}},"groups":[{{"name":"orchard","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-links","group_idx":0,"title":"Review crate counts","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	for p, i in WL_PROMPTS {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":`)
		json_write_str(&b, p)
		strings.write_string(&b, `,"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"Done.","steps":[]}`)
	}
	strings.write_string(&b, `]}]}`)
	return strings.to_string(b)
}

@(test)
test_links_in_sent_messages_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/web-links-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	dir := fmt.aprintf("%s/.diri-odin", home)
	defer delete(dir)
	_ = os.make_directory_all(dir)
	defer {wl_remove_tree(home); delete(home)}
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	path := fmt.aprintf("%s/state.json", dir)
	defer delete(path)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)wl_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-links" do select_agent(&g_app, ai)
	if !diri_os_headless_init(2.0, 1.0) do return
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg: [4]f32
	frames :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, n: int, events: []Event = nil) {
		for i in 0 ..< n {
			dark: bool
			ime: [4]f32
			diri_os_headless_frame_tick()
			_ = app_frame(raw_data(events), i == 0 ? i32(len(events)) : 0, WL_W, WL_H, 1.0 / 60, quads, qcap, qc, bg, &dark, &ime)
		}
	}
	png, has_png := os.lookup_env("DIRI_LINKS_PNG", context.allocator)
	defer if has_png do delete(png)
	for dark in ([2]bool{true, false}) {
		frames(quads, qcap, &qc, &bg, 40)
		if has_png {
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/chat-%s.png", png, dark ? "dark" : "light"), qc, WL_W, WL_H, &bg[0])
		}
		if dark do toggle_dark_mode(&g_app)
	}
	defer toggle_dark_mode(&g_app)

	for want in ([?]string {
		"https://github.com/orchard/crates/pull/482",
		"https://preview.orchard.dev/rows?season=autumn",
		"http://localhost:3000",
		"https://docs.orchard.dev/counting",
		"https://example.com/reports/2026/12/deliveries-by-row-and-crate-size-with-a-long-name-that-never-ends/summary?group=week&sort=desc",
	}) {
		hit: Rect
		for lk in g_app.words_wi.links[:g_app.words_wi.link_count] do if lk.url == want do hit = lk.r
		if !testing.expectf(t, hit.w > 20 && hit.h > 8, "%s is a link", want) do continue
		mx, my := hit.x + hit.w * 0.5, hit.y + hit.h * 0.5
		frames(quads, qcap, &qc, &bg, 2, {Event{kind = .Mouse_Move, x = mx, y = my}})
		testing.expectf(t, g_cursor_now == .Pointer, "%s: pointer is %v", want, g_cursor_now)
		g_test_opened_link.n = 0
		frames(quads, qcap, &qc, &bg, 2, {Event{kind = .Mouse_Down, x = mx, y = my}})
		frames(quads, qcap, &qc, &bg, 2, {Event{kind = .Mouse_Up, x = mx, y = my}})
		opened := string(g_test_opened_link.buf[:g_test_opened_link.n])
		if HAS_BROWSER && page_url_is_local(want) { // runs on this computer: beside the chat (file_open.odin)
			bi := -1
			for i in 0 ..< g_app.agent_count do if row_kind(&g_app.agents[i]) == .Browser do bi = i
			if testing.expectf(t, bi >= 0 && len(opened) == 0, "a click on %s opens a pane, not %q", want, opened) {
				testing.expect_value(t, browser_tab_url(app_browser_for_agent(&g_app, bi)), want)
				close_session_at(&g_app, bi)
				frames(quads, qcap, &qc, &bg, 40)
			}
			continue
		}
		testing.expectf(t, opened == want, "a click on %s opened %q", want, opened)
	}
}

// Plain, with a pill, and right to left: the text lays out as it measured, and each address is
// recorded once per line, whole.
@(test)
test_sent_links_keep_the_layout :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 8192)
	defer delete(quads)
	wi := new(Words_Interact)
	defer free(wi)
	url := "https://docs.orchard.dev/counting/Rows_(autumn)"
	for tmpl in ([?]string{"look (%s), then go", "@Codex look at %s, then go", "بص على %s، شكرا", "**look** at %s, then go"}) {
		text := fmt.tprintf(tmpl, url)
		for w in ([?]f32{120, 320, 700}) {
			words_interact_reset(wi, 0, Rect{0, 0, 2000, 2000})
			mw, mh := user_text_measure(text, w, 14, 20)
			dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			dw, dh := user_text_layout(&dl, text, 10, 10, w, 14, 20, th.text, &th, wi)
			testing.expectf(t, mw == dw && mh == dh, "%q at %v: measured %v x %v, drew %v x %v", text, w, mw, mh, dw, dh)
			testing.expectf(t, wi.link_count > 0, "%q at %v: no link", text, w)
			for lk in wi.links[:wi.link_count] {
				testing.expectf(t, lk.url == url, "%q at %v: opens %q", text, w, lk.url)
				testing.expectf(t, lk.r.x >= 10 && lk.r.x + lk.r.w <= 10 + w + 3, "%q at %v: link spans %v", text, w, lk.r)
			}
		}
	}
	// A reply's own words are untouched by the sent-message path.
	testing.expect(t, !g_words_cmds)
}

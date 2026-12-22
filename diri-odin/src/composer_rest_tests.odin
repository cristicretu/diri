package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Two chats side by side, through the real app_frame (headless Metal): the focus going from one to the
// other moves nothing in either composer, and no chat. DIRI_REST_PNG=<dir> also writes the frames.

@(private = "file")
Mark :: struct {x, y, w, h: f32}

@(private = "file")
rest_frames :: proc(n: int, draft := -1, side := "") {
	W, H :: f32(1300), f32(800)
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	for _ in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, W, H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	g_rest_qc = qc
	dir, has := os.lookup_env("DIRI_REST_PNG", context.temp_allocator)
	if !has || draft < 0 do return
	bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/draft%d-%s.png", dir, draft, side), qc, W, H, &bg[0])
}

@(private = "file")
g_rest_qc: i32

// The letters and icons of pane `pi`'s composer. Chat lines pass behind the box: those are clipped to
// the chat, so only what isn't counts. The caret is a plain rectangle.
@(private = "file")
rest_marks :: proc(pi: int) -> (out: [dynamic]Mark) { // on the heap: a frame frees the temp allocator
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	r := g_app.split_vis.pane_comp_rects[pi]
	chat := g_app.split_vis.pane_rects[pi]
	for q in quads[:g_rest_qc] {
		if q.kind == 0 || q.kind == 2 || !rect_contains(r, q.x + q.w * 0.5, q.y + q.h * 0.5) do continue
		if q.clip_w > 0 && q.clip_x < r.x - 1 && q.clip_y < r.y - 1 && q.clip_h < chat.h - 1 do continue
		if q.clip_w > 0 && q.clip_h > 0 && q.clip_y < r.y - 1 && q.clip_x > r.x + COMPOSER_TEXT_PAD_L + 0.6 do continue
		append(&out, Mark{q.x, q.y, q.w, q.h})
	}
	return
}

@(test)
test_split_focus_moves_nothing :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-rest-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		field_clear(&g_app.composer_field)
		thread_drafts_destroy(&g_app)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	for id, ti in ([2]string{"s-left", "s-right"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"ctx_used":84000,"ctx_window":200000,"messages":[`, id, ti == 0 ? "Parser drops a token" : "Release notes", home)
		for mi in 0 ..< 12 {
			if mi > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":"%s","steps":[]}}`, mi % 2 == 0, mi % 2 == 0 ? "Why does the last token go missing?" : "The reader waits for more input when a line ends without a newline, so the last token is never sent on.")
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"s-left"},{"k":"chat","id":"s-right"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-left"))
	rest_frames(20)
	vis := &g_app.split_vis

	drafts := [?]string{"", "keep the last token when the file ends early", "keep the last token\nand add a test\nthen open a pull request"}
	for draft, di in drafts {
		focus_split_pane(&g_app, 0, 0)
		rest_frames(2)
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, draft, true)
		rest_frames(90, di, "left")
		was: [2][dynamic]Mark
		for &w, pi in was do w = rest_marks(pi)
		defer for w in was do delete(w)
		comp, vp := vis.pane_comp_rects, vis.pane_vp_rects
		scroll := [2]f32{vis.pane_scrolls[0].offset, vis.pane_scrolls[1].offset}
		testing.expectf(t, len(was[0]) > 12 && len(was[1]) > 12, "draft %d: both composers are drawn (%d, %d)", di, len(was[0]), len(was[1]))
		if di == 2 do testing.expect(t, comp[0].h > comp[1].h + COMPOSER_LINE_H, "each box is as high as its own draft")

		focus_split_pane(&g_app, 0, 1)
		rest_frames(90, di, "right")
		for pi in 0 ..< 2 {
			now := rest_marks(pi)
			defer delete(now)
			testing.expectf(t, vis.pane_comp_rects[pi] == comp[pi] && vis.pane_vp_rects[pi] == vp[pi], "draft %d, pane %d: the box or the chat changed size: %v, then %v", di, pi, comp[pi], vis.pane_comp_rects[pi])
			testing.expectf(t, abs(vis.pane_scrolls[pi].offset - scroll[pi]) < 0.01, "draft %d, pane %d: the chat scrolled", di, pi)
			if !testing.expectf(t, len(now) == len(was[pi]), "draft %d, pane %d: %d marks, then %d", di, pi, len(was[pi]), len(now)) do continue
			for m, i in now {
				o := was[pi][i]
				if !testing.expectf(t, abs(m.x - o.x) < 0.3 && abs(m.y - o.y) < 0.3 && abs(m.w - o.w) < 0.3 && abs(m.h - o.h) < 0.3, "draft %d, pane %d: mark %d moved: %v, then %v", di, pi, i, o, m) do break
			}
		}
	}
}

package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The zoom view through the real app_frame (headless Metal) on a fixture chat whose prompt carries
// an image. DIRI_ZOOM_PNG=<dir> also writes stills and every frame of the flights (<dir>/open/NNN,
// <dir>/close/NNN) for the PR.

@(private = "file")
ZT_W :: f32(1180)
@(private = "file")
ZT_H :: f32(760)

@(private = "file")
g_zt: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
zt_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), ZT_W, ZT_H, 1.0 / 60, g_zt.quads, g_zt.qcap, &g_zt.qc, &g_zt.bg, &dark, &ime)
}

@(private = "file")
zt_settle :: proc(n := 12) {for _ in 0 ..< n do zt_frame()}

@(private = "file")
zt_shot :: proc(name: string) {
	if len(g_zt.png) == 0 do return
	path := fmt.tprintf("%s/%s.png", g_zt.png, name)
	bg := g_zt.bg
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_zt.qc, ZT_W, ZT_H, &bg[0])
}

// Steps frames until the zoom settles, writing each one to <png>/<dir>/NNN.png.
@(private = "file")
zt_film :: proc(dir: string, events: []Event) -> int {
	if len(g_zt.png) > 0 do _ = os.make_directory_all(fmt.tprintf("%s/%s", g_zt.png, dir))
	zt_frame(events)
	n := 0
	for ; n < 90; n += 1 {
		zt_shot(fmt.tprintf("%s/%03d", dir, n))
		// Linux and Windows have no full-size copy to fade in (plat_stubs.c), so open is settled there.
		hires_in := ODIN_OS != .Darwin || g_zoom.hires.value > 0.999
		if !g_zoom.active || (g_zoom.open && abs(g_zoom.t.value - 1) < 0.0005 && hires_in) do break
		zt_frame()
	}
	return n
}

@(private = "file")
zt_find :: proc(kind: f32) -> (Quad, bool) {
	for q in g_zt.quads[:g_zt.qc] do if q.kind == kind && q.w > 100 do return q, true
	return {}, false
}

// The last such quad: the zoomed image is drawn over everything else.
@(private = "file")
zt_find_last :: proc(kind: f32) -> (Quad, bool) {
	#reverse for q in g_zt.quads[:g_zt.qc] do if q.kind == kind && q.w > 100 do return q, true
	return {}, false
}

@(private = "file")
zt_thumb :: proc(key_tag: u64) -> (Zoom_Thumb, bool) {
	for i in 0 ..< g_zoom.prev_n do if g_zoom.prev[i].key & (u64(3) << 60) == key_tag do return g_zoom.prev[i], true
	return {}, false
}

@(private = "file")
zt_state_json :: proc(home, img: string, long := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-zoom"}},"groups":[{{"name":"site","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-zoom","group_idx":0,"title":"Agent lineup","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Can the lineup image be tighter on the left?","attachments":[`)
	json_write_str(&b, img)
	strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
	json_write_str(&b, fmt.tprintf("Here’s the [original](https://example.com/lineup.png).\n\n![Agent lineup](%s)", img))
	strings.write_string(&b, `,"steps":[]}`)
	if long do for i in 0 ..< 12 { // enough under it to scroll
		fmt.sbprintf(&b, `,{{"from_user":%v,"model_id":"claude-opus-5-5","text":"%s","steps":[]}}`, i % 2 == 0, i % 2 == 0 ? "And the next one?" : "Done. The margin is 24 points on both sides now, and the caption lines up with the first logo in the row.")
	}
	strings.write_string(&b, `]}]}`)
	return strings.to_string(b)
}

@(test)
test_attachment_zoom_flight :: proc(t: ^testing.T) {
	img := fmt.aprintf("%s/../../docs/images/diri-agent-lineup.png", #directory) // app_frame frees the temp allocator
	defer delete(img)
	if !os.exists(img) do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/attachment-zoom-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	defer {
		if g_zoom.active do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do zt_frame()
		for a in g_app.composer_attachments do delete(a)
		clear(&g_app.composer_attachments)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_ZOOM_PNG", context.allocator)
	g_zt.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)zt_state_json(home, img)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-zoom" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_zt.quads = diri_os_headless_quad_buf(&g_zt.qcap)
	zt_settle(30)

	// The prompt's thumbnail is registered where it was drawn.
	th, ok := zt_thumb(ZOOM_KEY_CHAT)
	if !testing.expect(t, ok, "the chat thumbnail registers") do return
	zt_shot("chat")
	cx, cy := th.r.x + th.r.w * 0.5, th.r.y + th.r.h * 0.5

	// A click opens it: it flies from the thumbnail to the middle of the window, then holds.
	open_frames := zt_film("open", {Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}})
	testing.expect(t, zoom_is_open(), "a click on the thumbnail opens it")
	testing.expectf(t, open_frames > 6 && open_frames < 90, "it animates and settles (%d frames)", open_frames)
	cimg := strings.clone_to_cstring(img, context.temp_allocator)
	nw, nh: f32
	q: Quad
	seen: bool
	when ODIN_OS == .Darwin {
		q, seen = zt_find(14)
		testing.expect(t, seen, "the full-size copy is drawn (shader kind 14)")
		testing.expect_value(t, diri_os_zoom_image(cimg, &nw, &nh), 1)
		testing.expect(t, q.u0 < 0.001 && q.v0 < 0.001 && q.u1 > 0.999 && q.v1 > 0.999, "showing the whole image")
	} else {
		// Linux and Windows have no full-size texture yet (plat_stubs.c: diri_os_zoom_image is -1),
		// so the atlas copy is what flies and fills the window, at the image's own proportions.
		testing.expect_value(t, diri_os_zoom_image(cimg, &nw, &nh), -1)
		u0, v0, u1, v1: f32
		testing.expect_value(t, diri_os_image_slot(cimg, &nw, &nh, &u0, &v0, &u1, &v1), 1)
		q, seen = zt_find_last(3)
		testing.expect(t, seen, "the atlas copy is drawn in its place (shader kind 3)")
	}
	fit := zoom_fit_rect(nw, nh, ZT_W, ZT_H)
	testing.expectf(t, abs(q.x - fit.x) < 1 && abs(q.w - fit.w) < 1 && abs(q.h - fit.h) < 1, "it fits the window (%v vs %v)", q, fit)
	zt_shot("open")

	// While open nothing underneath reacts; scrolling and typing are swallowed.
	before := g_app.chat_scroll.offset
	zt_frame({Event{kind = .Scroll, x = 600, y = 300, dy = -200}})
	testing.expect_value(t, g_app.chat_scroll.offset, before)
	testing.expect(t, zoom_is_open(), "still open after a scroll")

	// Esc sends it back to the thumbnail; the full-size copy is released.
	close_frames := zt_film("close", {Event{kind = .Key_Down, key = .Escape}})
	testing.expect(t, !g_zoom.active, "Esc closes it")
	testing.expectf(t, close_frames > 6, "the way back animates too (%d frames)", close_frames)
	_, seen = zt_find(14)
	testing.expect(t, !seen, "nothing of it left after closing")

	// A rendered Markdown image uses the same modal. The ordinary link stays a link
	// even though its destination also ends in .png.
	zt_settle()
	found_link, found_image := false, false
	for lk in g_app.words_wi.links[:g_app.words_wi.link_count] {
		if lk.url == "https://example.com/lineup.png" do found_link = lk.image.w == 0
		if lk.url == img && lk.image.w > 0 {
			found_image = true
			cx, cy = lk.r.x + lk.r.w * 0.5, lk.r.y + lk.r.h * 0.5
		}
	}
	testing.expect(t, found_link, "a text link stays a link")
	if !testing.expect(t, found_image, "the reply image is clickable") do return
	zt_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}})
	zt_settle(60)
	testing.expect(t, zoom_is_open() && g_zoom.path == img && g_zoom.key & ZOOM_KEY_KIND == ZOOM_KEY_MARKDOWN)
	zt_shot("reply-open")
	zt_frame({Event{kind = .Key_Down, key = .Escape}})
	zt_settle(60)
	testing.expect(t, !g_zoom.active, "back to the chat")

	// A composer attachment opens the same way (shown in the light theme); its remove badge isn't part of it.
	toggle_dark_mode(&g_app)
	defer toggle_dark_mode(&g_app)
	append(&g_app.composer_attachments, strings.clone(img))
	zt_settle(12)
	zt_shot("composer-light")
	cth, cok := zt_thumb(ZOOM_KEY_COMPOSER)
	if !testing.expect(t, cok, "the composer thumbnail registers") do return
	testing.expect(t, zoom_thumb_at(cth.exclude.x + cth.exclude.w * 0.5, cth.exclude.y + cth.exclude.h * 0.5) == nil, "the remove badge is not the thumbnail")
	ccx, ccy := cth.r.x + cth.r.w * 0.5, cth.r.y + cth.r.h * 0.6
	zt_frame({Event{kind = .Mouse_Down, x = ccx, y = ccy}})
	testing.expect(t, zoom_is_open(), "a click on the composer thumbnail opens it")
	zt_settle(40)
	zt_shot("composer-open-light")
	zt_frame({Event{kind = .Mouse_Down, x = 20, y = 20}})
	testing.expect(t, !zoom_is_open(), "a click anywhere closes it")
	zt_settle(60)
	testing.expect(t, !g_zoom.active, "and it lands")
	testing.expect_value(t, len(g_app.composer_attachments), 1)
}

// Sent back half way up, then the chat scrolls the thumbnail out of view under it: it turns round
// without a jolt and keeps heading for the thumbnail's place in the chat, wherever that has got to.
@(test)
test_attachment_zoom_lands_in_a_scrolling_chat :: proc(t: ^testing.T) {
	img := fmt.aprintf("%s/../../docs/images/diri-agent-lineup.png", #directory)
	defer delete(img)
	if !os.exists(img) do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/attachment-zoom-scroll-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	defer {wl_remove_tree(home); delete(home)}
	defer {
		if g_zoom.active do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do zt_frame()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_ZOOM_PNG", context.allocator)
	g_zt.png = has_png ? png : ""
	defer {
		g_zt.png = ""
		if has_png do delete(png)
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)zt_state_json(home, img, long = true)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-zoom" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_zt.quads = diri_os_headless_quad_buf(&g_zt.qcap)
	zt_settle(30)
	nw, nh: f32
	cimg := strings.clone_to_cstring(img, context.allocator)
	defer delete(cimg)
	for reply in ([2]bool{false, true}) { // the prompt's thumbnail, then the picture in the answer
		for _ in 0 ..< 20 do zt_frame({Event{kind = .Scroll, x = 700, y = 300, dy = 200}})
		zt_settle(10)
		testing.expect(t, g_app.chat_scroll.offset < 1, "at the top")
		hit: Rect
		if th, ok := zt_thumb(ZOOM_KEY_CHAT); !reply && ok do hit = th.r
		if reply do for lk in g_app.words_wi.links[:g_app.words_wi.link_count] do if lk.url == img && lk.image.w > 0 do hit = lk.r
		if !testing.expect(t, hit.w > 0, "it is on screen") do return
		cx, cy := hit.x + hit.w * 0.5, hit.y + hit.h * 0.5
		zt_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}})
		if !testing.expect(t, zoom_is_open()) do return
		slot := g_zoom.src
		film := reply ? "zoom-reply" : "zoom-sent"
		if len(g_zt.png) > 0 do _ = os.make_directory_all(fmt.tprintf("%s/%s", g_zt.png, film))
		n := 0
		next :: proc(film: string, n: ^int, events: []Event = nil) {
			zt_shot(fmt.tprintf("%s/%03d", film, n^))
			n^ += 1
			zt_frame(events)
		}
		for _ in 0 ..< 5 do next(film, &n)
		rising, at := g_zoom.t.vel, g_zoom.t.value
		testing.expect(t, rising > 1, "on its way up")
		next(film, &n, {Event{kind = .Key_Down, key = .Escape}})
		testing.expectf(t, g_zoom.t.value > at, "it was going up, so it goes on a little before it turns: %v, then %v", at, g_zoom.t.value)

		if diri_os_zoom_image(cimg, &nw, &nh) != 1 {
			u0, v0, u1, v1: f32
			_ = diri_os_image_slot(cimg, &nw, &nh, &u0, &v0, &u1, &v1)
		}
		fit := zoom_fit_rect(nw, nh, ZT_W, ZT_H)
		gone := false
		for i := 0; g_zoom.active && i < 90; i += 1 {
			next(film, &n, i < 12 ? {Event{kind = .Scroll, x = 700, y = 300, dy = reply ? -14 : -70}} : nil)
			if !g_zoom.active do break
			_, shown := zt_thumb(ZOOM_KEY_CHAT)
			gone |= !shown
			home_r := slot
			home_r.y -= g_app.chat_scroll.offset
			want := lerp_rect(home_r, fit, g_zoom.t.value)
			q: Quad
			for c in g_zt.quads[:g_zt.qc] do if c.kind == 14 || c.kind == 3 && abs(c.w - want.w) < 1 do q = c
			if q.w == 0 do continue // under the header by now
			testing.expectf(t, abs(q.y - want.y) < 1 && abs(q.x - want.x) < 1, "%s, frame %d: the image is at %v, its way home is at %v", film, i, q.y, want.y)
		}
		for _ in 0 ..< 6 do next(film, &n)
		testing.expect(t, reply || gone, "the thumbnail did scroll out of view")
		testing.expect(t, !g_zoom.active, "and it lands")
	}
}

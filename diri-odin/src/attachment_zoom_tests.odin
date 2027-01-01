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
	for i in 0 ..< g_zoom.prev_n do if g_zoom.prev[i].key & ZOOM_KEY_KIND == key_tag do return g_zoom.prev[i], true
	return {}, false
}

@(private = "file")
zt_state_json :: proc(home, img: string, long := false, second_chat := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-zoom"},"groups":[{"name":"site","path":`)
	json_write_str(&b, home)
	strings.write_string(&b, `}],"threads":[{"id":"t-zoom","group_idx":0,"title":"Agent lineup","cwd":`)
	json_write_str(&b, home)
	fmt.sbprintf(&b, `,"model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Can the lineup image be tighter on the left?","attachments":[`)
	json_write_str(&b, img)
	strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
	json_write_str(&b, fmt.tprintf("Here’s the [original](https://example.com/lineup.png).\n\n![Agent lineup](%s)", img))
	strings.write_string(&b, `,"steps":[]}`)
	if long do for i in 0 ..< 12 { // enough under it to scroll
		fmt.sbprintf(&b, `,{{"from_user":%v,"model_id":"claude-opus-5-5","text":"%s","steps":[]}}`, i % 2 == 0, i % 2 == 0 ? "And the next one?" : "Done. The margin is 24 points on both sides now, and the caption lines up with the first logo in the row.")
	}
	strings.write_string(&b, `]}`)
	if second_chat {
		strings.write_string(&b, `,{"id":"t-review","group_idx":0,"title":"Review the new layout","cwd":`)
		json_write_str(&b, home)
		fmt.sbprintf(&b, `,"model_id":"claude-opus-5-5","last_provider":"claude","updated_at":%d,"messages":[{{"from_user":true,"text":"Which layout should we use?"}},{{"text":"![Screen recording](demo.webm)"}}]}}`, diri_now_unix() - 60)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(test)
test_media_drag_threshold_and_missing_file :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir, err := os.make_directory_temp("", "diri-drag-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	file := fmt.tprintf("%s/Screen recording.mov", dir)
	if !testing.expect(t, os.write_entire_file(file, "video") == nil) do return
	saved := g_zoom.press
	defer g_zoom.press = saved
	down := Event{kind = .Mouse_Down, x = 20, y = 30}
	testing.expect(t, media_press(.Thumb, down, ZOOM_KEY_CHAT, file))
	testing.expect(t, diri_media_drag_path(16, 34) == nil && g_zoom.press.kind == .Thumb, "4 pt on each axis is still a click")
	got := diri_media_drag_path(15.9, 30)
	when ODIN_OS == .Darwin {
		testing.expect(t, got != nil && string(got) == file && g_zoom.press.kind == .None)
		testing.expect(t, diri_media_drag_path(15, 30) == nil, "one session per press")
	} else {
		testing.expect(t, got == nil, "no native drag here")
	}
	testing.expect(t, media_press(.Thumb, down, ZOOM_KEY_CHAT, file))
	_ = os.remove(file)
	testing.expect(t, diri_media_drag_path(20, 35) == nil, "gone since the press")
	for path in ([]string{dir, "https://example.com/image.png", "relative.png"}) {
		testing.expect(t, media_press(.Thumb, down, ZOOM_KEY_CHAT, path))
		testing.expect(t, diri_media_drag_path(20, 35) == nil)
	}
}

// From the actual chat to AppKit's file URL and back through Drop_Files, using
// a private pasteboard. DIRI_MEDIA_DRAG_PNG writes the Metal frames.
@(test)
test_media_drag_back_into_chat :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		context.allocator = runtime.default_allocator()
		saved := test_home_save()
		defer test_home_restore(saved)
		home, err := os.make_directory_temp("", "diri-media-drag-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(home); delete(home)}
		os.set_env("HOME", home)
		_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
		img := fmt.aprintf("%s/Lineup \"A\" 图.png", home)
		defer delete(img)
		if !testing.expect(t, os.copy_file(img, #directory + "/../../docs/images/diri-agent-lineup.png") == nil) do return
		video := fmt.aprintf("%s/demo.webm", home)
		defer delete(video)
		if !testing.expect(t, os.write_entire_file(video, "no poster") == nil) do return
		png := os.get_env("DIRI_MEDIA_DRAG_PNG", context.allocator)
		g_sc.png = png
		defer {g_sc.png = ""; delete(png)}
		diri_os_wake_owner_only(true)
		g_drop = {}
		defer {
			diri_os_clear_dropped_paths()
			diri_os_wake_owner_only(false)
			if g_zoom.open do zoom_close()
			for _ in 0 ..< 90 do if g_zoom.active do sc_frame()
			composer_clear_attachments(&g_app)
			thread_drafts_destroy(&g_app)
			g_drop = {}
			store_state_destroy(&g_app.client.state)
			g_app.client.state = {}
			g_app.client.has_state = false
			for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
			delete(g_app.ui_view.entries)
			g_app.ui_view = {}
		}
		if !testing.expect(t, diri_os_headless_init(2, 1)) do return
		g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
		if !sc_load(t, home, zt_state_json(home, img, second_chat = true), "t-zoom") do return
		sc_shot("01-chat")
		press :: proc(t: ^testing.T, tag: u64) -> (x, y: f32) {
			th, ok := zt_thumb(tag)
			testing.expect(t, ok, "the image was registered")
			x, y = th.hit.x + th.hit.w * 0.5, th.hit.y + th.hit.h * 0.5
			sc_frame(Event{kind = .Mouse_Down, x = x, y = y})
			testing.expect(t, !zoom_is_open() && !g_app.mouse_down)
			return
		}
		x, y := press(t, ZOOM_KEY_CHAT)
		testing.expect(t, !diri_os_test_media_drag(x + 4, y - 4, &g_drop.payload))
		if !testing.expect(t, diri_os_test_media_drag(x + 5, y, &g_drop.payload), "a file URL with a small preview") do return
		g_drop.payload_gen = diri_os_drag_payload(nil)
		testing.expect_value(t, g_drop.payload, Drop_Payload{items = 1, images = 1, from_chat = 1})
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
		testing.expect(t, !g_drop.accept, "letting go on the source cancels")
		comp: Rect
		for s in g_drop.surfaces[:g_drop.surface_count] do if s.kind == .Composer do comp = s.r
		if !testing.expect(t, comp.w > 0) do return
		x, y = comp.x + comp.w * 0.5, comp.y + comp.h * 0.5
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
		sc_settle(10)
		testing.expect(t, g_drop.accept && g_drop.target.kind == .Composer)
		sc_shot("02-over-composer")
		sc_frame(Event{kind = .Drop_Files, x = x, y = y})
		sc_settle()
		testing.expect(t, len(g_app.composer_attachments) == 1 && g_app.composer_attachments[0] == img)
		sc_shot("03-attached")
		x, y = press(t, ZOOM_KEY_COMPOSER)
		testing.expect(t, diri_os_test_media_drag(x, y - 8, &g_drop.payload), "the draft's image drags too")
		sc_frame(Event{kind = .Drag_Leave})
		sc_settle(10)
		testing.expect(t, len(g_app.composer_attachments) == 1 && !zoom_is_open())
		composer_clear_attachments(&g_app)
		sc_settle()

		x, y = press(t, ZOOM_KEY_MARKDOWN)
		testing.expect(t, diri_os_test_media_drag(x + 8, y, &g_drop.payload), "the reply drags without opening")
		x, y = press(t, ZOOM_KEY_MARKDOWN)
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		sc_settle(60)
		if !testing.expect(t, zoom_is_open()) do return
		sc_shot("04-large")
		r := g_zoom.pic.fit
		x, y = r.x + r.w * 0.5, r.y + r.h * 0.5
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y})
		if !testing.expect(t, diri_os_test_media_drag(x - 9, y, &g_drop.payload) && !zoom_is_open(), "the large view uncovers the sidebar") do return
		x, y = sc_at("t-review")
		sc_frame(Event{kind = .Drag_Update, x = x, y = y})
		sc_settle(30)
		testing.expect(t, g_drop.accept && g_drop.target.row && g_drop.target.agent == find_agent_idx_by_id(&g_app, "t-review"))
		sc_shot("05-over-chat")
		sc_frame(Event{kind = .Drop_Files, x = x, y = y})
		sc_settle()
		testing.expect(t, sc_open() == "review" && g_app.beh.focused_id == ID_COMPOSER_INPUT)
		testing.expect(t, len(g_app.composer_attachments) == 1 && g_app.composer_attachments[0] == img && os.is_file(img))
		sc_shot("06-other-chat")
		x, y = press(t, ZOOM_KEY_MARKDOWN)
		file := diri_media_drag_path(x + 5, y)
		testing.expect(t, file != nil && string(file) == video, "a recording without a poster still drags as a file")
	}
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
	zt_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}})
	testing.expect(t, !zoom_is_open(), "a press alone does not open it")
	zt_frame({Event{kind = .Mouse_Move, x = cx + 4, y = cy - 4}})
	open_frames := zt_film("open", {Event{kind = .Mouse_Up, x = cx + 4, y = cy - 4}})
	testing.expect(t, zoom_is_open(), "a click on the thumbnail opens it")
	testing.expectf(t, open_frames > 6 && open_frames < 90, "it animates and settles (%d frames)", open_frames)
	cimg := strings.clone_to_cstring(img, context.temp_allocator)
	nw, nh: f32
	q: Quad
	seen: bool
	when ODIN_OS != .Windows {
		q, seen = zt_find(14)
		testing.expect(t, seen, "the full-size copy is drawn (shader kind 14)")
		testing.expect_value(t, diri_os_zoom_image(cimg, &nw, &nh), 1)
		testing.expect(t, q.u0 < 0.001 && q.v0 < 0.001 && q.u1 > 0.999 && q.v1 > 0.999, "showing the whole image")
	} else {
		// Windows has no full-size texture yet (plat_stubs.c: diri_os_zoom_image is -1),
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
	testing.expect(t, !zoom_is_open(), "the reply waits for release too")
	zt_frame({Event{kind = .Mouse_Up, x = cx, y = cy}})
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
	zt_frame({Event{kind = .Mouse_Move, x = ccx + 5, y = ccy}})
	zt_frame({Event{kind = .Mouse_Up, x = ccx, y = ccy}})
	testing.expect(t, !zoom_is_open(), "moving back after crossing the threshold is not a click")
	zt_frame({Event{kind = .Mouse_Down, x = ccx, y = ccy}, Event{kind = .Mouse_Up, x = ccx, y = ccy}})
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
		zt_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}, Event{kind = .Mouse_Up, x = cx, y = cy}})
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

// What a click on a reply's picture must leave alone: the chat's controls over it, and the file menu.
@(test)
test_reply_picture_clicks :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/reply-clicks-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	dir := fmt.aprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	defer {wl_remove_tree(home); delete(home); delete(dir)}
	img := fmt.aprintf("%s/after.png", home)
	defer delete(img)
	if !testing.expect(t, os.copy_file(img, #directory + "/../../docs/images/diri-agent-lineup.png") == nil) do return
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		if g_zoom.open do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do zt_frame()
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.splits[0] = {}
		g_app.ctx_menu = {}
		g_ctx_file = {}
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	// Words, the reply with the picture, then more words: the picture can pass under every control.
	words :: proc(b: ^strings.Builder, n: int) {
		for i in 0 ..< n do fmt.sbprintf(b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":"Some words to scroll past, and a few more of them.","steps":[]}},`, i % 2 == 0)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-left"},"groups":[{"name":"site","path":`)
	json_write_str(&b, home)
	strings.write_string(&b, `}],"threads":[`)
	for id, i in ([2]string{"s-left", "s-right"}) {
		if i > 0 do strings.write_string(&b, ",")
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":`, id, id)
		json_write_str(&b, home)
		fmt.sbprintf(&b, `,"model_id":"claude-opus-5-5","last_provider":"claude","updated_at":%d,"messages":[`, diri_now_unix() - i64(i))
		words(&b, 12)
		strings.write_string(&b, `{"from_user":false,"model_id":"claude-opus-5-5","text":`)
		json_write_str(&b, fmt.tprintf("Here’s the [original](https://example.com/lineup.png).\n\n![After](%s)", img))
		strings.write_string(&b, `,"steps":[]},`)
		words(&b, 11)
		strings.write_string(&b, `{"from_user":false,"model_id":"claude-opus-5-5","text":"Done.","steps":[]}]}`)
	}
	strings.write_string(&b, `]}`)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-left"))
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_zt.quads = diri_os_headless_quad_buf(&g_zt.qcap)
	zt_settle(30)

	picture :: proc(pane: u64) -> Rect {
		for &th in g_zoom.prev[:g_zoom.prev_n] do if th.key & ZOOM_KEY_KIND == ZOOM_KEY_MARKDOWN && th.key >> 40 & 0xff == pane do return th.hit
		return {}
	}
	click :: proc(x, y: f32) {
		zt_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y}})
		zt_frame({Event{kind = .Mouse_Up, x = x, y = y}})
	}
	bring :: proc(sc: ^Scroll_Area, pane: u64, x, y: f32) -> bool { // the picture under (x, y)
		for _ in 0 ..< 20 do zt_frame({Event{kind = .Scroll, x = x, y = y, dy = 200}}) // away from the end, which it would follow
		zt_settle(60)
		for _ in 0 ..< 400 {
			zt_frame()
			if r := picture(pane); rect_contains(r, x, y) && r.h > 60 do return true
			sc.offset += 8
		}
		return false
	}
	shut :: proc() {
		if g_zoom.open do zoom_close()
		for _ in 0 ..< 120 do if g_zoom.active do zt_frame()
	}
	sc := &g_app.chat_scroll
	zt_settle(60)

	// Jump to latest.
	j := g_app.msg_scroller.jump_btn_r
	jx, jy := j.x + j.w * 0.5, j.y + j.h * 0.5
	if !testing.expect(t, bring(sc, 0, jx, jy), "the picture is under the button") do return
	zt_settle(30)
	was := sc.offset
	click(jx, jy)
	zt_settle(60)
	testing.expect(t, !zoom_is_open() && sc.offset > was + 100, "the button jumps, the picture stays shut")
	shut()

	// The find bar.
	if !testing.expect(t, bring(sc, 0, jx, jy - 200)) do return
	r := picture(0)
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	find_open, find_bar := g_find.open, g_find.bar_r
	g_find.open, g_find.bar_r = true, Rect{cx - 20, cy - 10, 40, 20}
	testing.expect(t, chat_controls_at(&g_app, g_app.words_wi.clip_vp, cx, cy) && !chat_controls_at(&g_app, g_app.words_wi.clip_vp, cx, cy + 20))
	g_find.open, g_find.bar_r = find_open, find_bar

	// The link above it scrolls out of view between the press and the release, as in a reply being written.
	for _ in 0 ..< 200 {
		if g_app.words_wi.link_count < 2 do break
		sc.offset += 4
		zt_frame()
	}
	for _ in 0 ..< 20 {
		if g_app.words_wi.link_count >= 2 do break
		sc.offset -= 1
		zt_frame()
	}
	r = picture(0)
	cx, cy = r.x + r.w * 0.5, r.y + r.h * 0.5
	testing.expect_value(t, g_app.words_wi.link_count, 2)
	zt_frame({Event{kind = .Mouse_Move, x = cx, y = cy}, Event{kind = .Mouse_Down, x = cx, y = cy}})
	sc.offset += 30
	zt_settle(2)
	testing.expect_value(t, g_app.words_wi.link_count, 1)
	zt_frame({Event{kind = .Mouse_Up, x = cx, y = cy}})
	testing.expect(t, zoom_is_open(), "it is still the same picture")
	shut()

	// The menu of a right click: the link's, which knows the session's folder and so the file's diff.
	r = picture(0)
	cx, cy = r.x + r.w * 0.5, r.y + r.h * 0.5
	zt_frame({Event{kind = .Right_Mouse_Down, x = cx, y = cy}})
	testing.expect(t, g_ctx_file.valid && string(g_ctx_file.base[:g_ctx_file.base_len]) == home, "looked up in the session's folder")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	zt_settle(20)
	// A web picture has no file to show. Nothing is downloaded here: only the address is swapped.
	web := "https://example.com/chart.png"
	for &th in g_zoom.prev[:g_zoom.prev_n] do if th.key & ZOOM_KEY_KIND == ZOOM_KEY_MARKDOWN do th.path_n = copy(th.path[:], web)
	for &lk in g_app.words_wi.links[:g_app.words_wi.link_count] do if lk.image.w > 0 do lk.url = web
	zt_frame({Event{kind = .Right_Mouse_Down, x = cx, y = cy}})
	testing.expect(t, !g_ctx_file.valid, "no file menu for an address")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	zt_settle(20)

	// In a split, a picture of the other chat opens and takes the focus there.
	g_app.ui_view.path = ""
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"s-left"},{"k":"chat","id":"s-right"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-left"))
	zt_settle(60)
	vp := g_app.split_vis.pane_vp_rects[1]
	if !testing.expect(t, bring(&g_app.split_vis.pane_scrolls[1], 2, vp.x + 100, vp.y + vp.h * 0.5), "the other pane's picture is there") do return
	testing.expect_value(t, g_app.splits[0].focused, 0)
	track, _, _, _, shown := scroll_area_thumb_metrics(vp, &g_app.split_vis.pane_scrolls[1])
	testing.expect(t, shown && chat_controls_at(&g_app, {}, track.x + 8, track.y + 40), "its scrollbar is its own")
	r = picture(2)
	click(r.x + r.w * 0.5, r.y + r.h * 0.5)
	testing.expect(t, zoom_is_open() && g_zoom.path == img)
	testing.expect_value(t, g_app.splits[0].focused, 1)
	shut()

	// The file is gone, the picture is still on screen.
	_ = os.remove(img)
	zt_settle(3)
	r = picture(2)
	if !testing.expect(t, r.w > 0) do return
	click(r.x + r.w * 0.5, r.y + r.h * 0.5)
	testing.expect(t, zoom_is_open(), "what is shown can be opened")
}

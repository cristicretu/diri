package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// What GitHub's API answered on 2026-12-13, cut to six releases: a draft, Diri 1.0's v2.0.4, the
// 2.0.4 and 2.0.3 notes, a beta and the odin-latest feed holder.
WN_FIXTURE :: #load("testdata/whats_new_releases.json", string)

WN_GIF_URL :: "https://raw.githubusercontent.com/cristicretu/diri/6e297d391dc7d068d3cad0b058ca8613d2c9eb2d/diri-odin/docs/assets/state-edges/canvas-states.gif"
WN_PNG_URL :: "https://github.com/user-attachments/assets/7f71ebc8-f711-4757-bc77-7aba0c8756fa"

@(private = "file")
wn_t_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-wn-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.tick_now()._nsec)
	wn_mkdirs(dir)
	return dir
}

@(private = "file")
wn_t_rm :: proc(dir: string) {
	if fis, err := os.read_all_directory_by_path(fmt.tprintf("%s/img", dir), context.temp_allocator); err == nil {
		for fi in fis do _ = os.remove(fmt.tprintf("%s/img/%s", dir, fi.name))
	}
	_ = os.remove(fmt.tprintf("%s/img", dir))
	for f in ([]string{"releases.json", "images.json"}) do _ = os.remove(fmt.tprintf("%s/%s", dir, f))
	_ = os.remove(dir)
}

@(private = "file")
WN_T_PNG := [24]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 5, 0, 0, 0, 3, 32} // 1280 x 800

@(test)
test_whats_new_tags_and_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for tag in ([]string{"odin-v2.0.4", "odin-v10.20.30"}) {
		_, ok := wn_version_of_tag(tag)
		testing.expect(t, ok, tag)
	}
	for tag in ([]string{"v2.0.4", "odin-latest", "odin-v2.0.0-beta.9", "odin-v2.0", "odin-v2..0", "odin-v2.0.4.1", "odin-v"}) {
		_, ok := wn_version_of_tag(tag)
		testing.expect(t, !ok, tag)
	}
	testing.expect(t, wn_version_less("2.0.9", "2.0.10"))
	testing.expect(t, !wn_version_less("2.1.0", "2.0.10"))
	testing.expect(t, !wn_version_less("2.0.4", "2.0.4"))
}

@(test)
test_whats_new_parses_github_releases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rels, ok := wn_parse_api(transmute([]u8)string(WN_FIXTURE), context.temp_allocator)
	testing.expect(t, ok)
	// Not the draft, not Diri 1.0's v2.0.4, not the beta, not odin-latest.
	testing.expect_value(t, len(rels), 2)
	if len(rels) != 2 do return
	testing.expect_value(t, rels[0].version, "2.0.4")
	testing.expect_value(t, rels[1].version, "2.0.3")
	testing.expect_value(t, rels[0].date, "2026-12-13")
	testing.expect_value(t, rels[0].url, "https://github.com/cristicretu/diri/releases/tag/odin-v2.0.4")
	testing.expect(t, strings.has_prefix(rels[0].body, "### See which agents are done, waiting or working"))
	_, bad := wn_parse_api(transmute([]u8)string(`{"message":"API rate limit exceeded"}`), context.temp_allocator)
	testing.expect(t, !bad, "an error answer is not an empty list")
}

@(test)
test_whats_new_204_body_into_text_and_pictures :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rels, _ := wn_parse_api(transmute([]u8)string(WN_FIXTURE), context.temp_allocator)
	segs := wn_segments(rels[0].body)
	kinds := make([dynamic]Wn_Seg_Kind, context.temp_allocator)
	for s in segs do append(&kinds, s.kind)
	testing.expect_value(t, len(segs), 5)
	if len(segs) != 5 do return
	testing.expect(t, kinds[0] == .Text && kinds[1] == .Image && kinds[2] == .Text && kinds[3] == .Image && kinds[4] == .Text)
	testing.expect_value(t, segs[1].url, WN_GIF_URL)
	testing.expect(t, strings.has_prefix(segs[1].text, "Sessions as tiles on the canvas."))
	testing.expect_value(t, segs[3].url, WN_PNG_URL)
	testing.expect(t, strings.has_prefix(segs[0].text, "### See which"))
	testing.expect(t, strings.has_prefix(segs[2].text, "### New on Linux and Windows"))
	testing.expect(t, strings.has_suffix(segs[4].text, "SmartScreen warns before the first launch."))
	// The text runs are Markdown the chat renderer knows: headings, bold, code, bullets.
	doc := words_parse(segs[2].text)
	heads, items := 0, 0
	for b in doc.blocks {
		heads += b.kind == .Heading ? 1 : 0
		items += b.kind == .List_Item ? 1 : 0
	}
	testing.expect_value(t, heads, 1)
	testing.expect_value(t, items, 0)
	doc = words_parse(segs[4].text)
	for b in doc.blocks do items += b.kind == .List_Item ? 1 : 0
	testing.expect_value(t, items, 10)
	urls := wn_image_urls(rels[:])
	testing.expect_value(t, len(urls), 2)
	alt, url, ok := wn_image_line(`![a b](https://x.test/p.png "title")`)
	testing.expect(t, ok && alt == "a b" && url == "https://x.test/p.png")
	_, _, ok = wn_image_line("Some ![inline](https://x.test/p.png) picture")
	testing.expect(t, !ok, "a picture inside a sentence stays in the text")
}

@(test)
test_whats_new_lays_out_the_204_notes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := g_wn
	defer g_wn = saved
	g_wn = {}
	rels, _ := wn_parse_api(transmute([]u8)string(WN_FIXTURE), context.temp_allocator)
	th := theme_dark()
	app: ^App_State = &g_app

	// Pictures not kept and not coming: one line each, a link.
	h_links := wn_release_draw(nil, app, &rels[0], 0, 0, 0, 584, &th, -1, -1)
	imgs := []Wn_Image{{url = WN_GIF_URL, file = "0000000000000001", w = 800, h = 550}, {url = WN_PNG_URL, file = "0000000000000002", w = 1280, h = 800}}
	g_wn.images = imgs
	h := wn_release_draw(nil, app, &rels[0], 0, 0, 0, 584, &th, -1, -1)
	gw, gh := wn_image_size(800, 550, 584)
	pw, ph := wn_image_size(1280, 800, 584)
	testing.expect_value(t, gw, f32(584))
	testing.expect(t, abs(gh - 584 * 550.0 / 800) < 0.01)
	testing.expect_value(t, ph, f32(365))
	testing.expect_value(t, pw, f32(584))
	testing.expect(t, abs((h - h_links) - (gh + 18 + ph + 18 - 2 * (40 + 14))) < 0.5, fmt.tprintf("pictures take their own height: %v vs %v", h, h_links))
	g_wn.images = nil
	narrow := wn_release_draw(nil, app, &rels[0], 0, 0, 0, 300, &th, -1, -1)
	testing.expect(t, narrow > h_links, "a narrower column wraps the text onto more lines")
	// A tall picture stops at the cap and keeps its shape.
	tw, th_ := wn_image_size(400, 2000, 584)
	testing.expect_value(t, th_, WN_IMG_MAX_H)
	testing.expect(t, abs(tw - WN_IMG_MAX_H * 0.2) < 0.01)
	// Never wider than it is.
	sw, _ := wn_image_size(200, 100, 584)
	testing.expect_value(t, sw, f32(200))
}

@(test)
test_whats_new_cache_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := wn_t_dir("cache")
	defer wn_t_rm(dir)
	rels, _ := wn_parse_api(transmute([]u8)string(WN_FIXTURE), context.temp_allocator)
	testing.expect(t, wn_cache_write(dir, 1796900000, rels[:]))
	a: virtual.Arena
	_ = virtual.arena_init_growing(&a)
	defer virtual.arena_destroy(&a)
	back, fetched, ok := wn_cache_read(dir, virtual.arena_allocator(&a))
	testing.expect(t, ok)
	testing.expect_value(t, fetched, i64(1796900000))
	testing.expect_value(t, len(back), len(rels))
	for r, i in back {
		if i >= len(rels) do break
		testing.expect(t, r == rels[i], r.version)
	}
	imgs := []Wn_Image{{url = WN_GIF_URL, file = "00000000000000ab", w = 800, h = 550}, {url = "https://x.test/a.webp", file = "00000000000000cd", w = 10, h = 20, webp = true}}
	testing.expect(t, wn_images_write(dir, imgs))
	got, iok := wn_images_read(dir, virtual.arena_allocator(&a))
	testing.expect(t, iok && len(got) == 2)
	if len(got) == 2 do testing.expect(t, got[0] == imgs[0] && got[1] == imgs[1])
	// Nothing kept: nothing read, and no error.
	_, _, none := wn_cache_read(fmt.tprintf("%s/missing", dir), context.temp_allocator)
	testing.expect(t, !none)
}

@(private = "file")
wn_t_get :: proc(url: string) -> (string, bool) {
	switch url {
	case "https://x.test/a.png":
		return strings.clone(string(WN_T_PNG[:])), true
	case "https://x.test/page.html":
		return strings.clone("<html>not a picture</html>"), true
	}
	return "", false
}

@(private = "file")
wn_t_offline :: proc(url: string) -> (string, bool) {return "", false}

@(test)
test_whats_new_pictures_kept_and_offline :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := wn_t_dir("img")
	defer wn_t_rm(dir)
	stale := fmt.tprintf("%s/img/%s", dir, wn_file_for("https://x.test/gone.png"))
	_ = os.write_entire_file(stale, WN_T_PNG[:])
	urls := []string{"https://x.test/a.png", "https://x.test/page.html", "https://x.test/down.png"}
	got := wn_sync_images(dir, urls, wn_t_get, context.temp_allocator)
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {
		testing.expect_value(t, got[0].url, "https://x.test/a.png")
		testing.expect(t, got[0].w == 1280 && got[0].h == 800)
	}
	testing.expect(t, !os.exists(stale), "a picture no release has is removed")
	testing.expect(t, os.exists(fmt.tprintf("%s/img/%s", dir, wn_file_for("https://x.test/a.png"))))
	// Offline: what was kept is still there, read from disk, and what wasn't stays missing.
	again := wn_sync_images(dir, urls, wn_t_offline, context.temp_allocator)
	testing.expect_value(t, len(again), 1)
	kept, _ := wn_images_read(dir, context.temp_allocator)
	testing.expect_value(t, len(kept), 1)

	// The sheet with nothing kept: loading while asking, then one line and the release page.
	testing.expect_value(t, wn_view(0, true, false), Wn_View.Loading)
	testing.expect_value(t, wn_view(0, false, true), Wn_View.Offline)
	testing.expect_value(t, wn_view(2, false, true), Wn_View.Notes)
	testing.expect_value(t, wn_page_url("2.0.4"), "https://github.com/cristicretu/diri/releases/tag/odin-v2.0.4")
	testing.expect_value(t, wn_page_url(""), "https://github.com/cristicretu/diri/releases")
}

@(test)
test_whats_new_picture_sizes_from_headers :: proc(t: ^testing.T) {
	w, h, ok, webp := wn_image_dims(WN_T_PNG[:])
	testing.expect(t, ok && w == 1280 && h == 800 && !webp)
	gif := [10]u8{'G', 'I', 'F', '8', '9', 'a', 0x20, 0x03, 0x26, 0x02}
	w, h, ok, _ = wn_image_dims(gif[:])
	testing.expect(t, ok && w == 800 && h == 550)
	vp8x: [30]u8
	copy(vp8x[:], "RIFF\x00\x00\x00\x00WEBPVP8X")
	vp8x[24], vp8x[25], vp8x[27], vp8x[28] = 0x1F, 0x03, 0x1F, 0x02 // 800 x 544
	w, h, ok, webp = wn_image_dims(vp8x[:])
	testing.expect(t, ok && webp && w == 800 && h == 544)
	jpg := [?]u8{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0, 0, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x01, 0x90, 0x02, 0x58, 0x03, 0, 0, 0}
	w, h, ok, _ = wn_image_dims(jpg[:])
	testing.expect(t, ok && w == 600 && h == 400, fmt.tprintf("%d x %d", w, h))
	_, _, ok, _ = wn_image_dims(transmute([]u8)string("<html>"))
	testing.expect(t, !ok)
}

@(test)
test_whats_new_gif_frames_and_dates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d := []f32{100, 50, 200}
	i, wait := wn_frame_at(d, 0)
	testing.expect(t, i == 0 && wait == 100)
	i, wait = wn_frame_at(d, 120)
	testing.expect(t, i == 1 && wait == 30)
	i, _ = wn_frame_at(d, 350 + 160) // loops
	testing.expect_value(t, i, 2)
	testing.expect_value(t, wn_date_label(.EN, "2026-12-13"), "December 13, 2026")
	testing.expect_value(t, wn_date_label(.ES, "2026-12-13"), "13 de diciembre de 2026")
	testing.expect_value(t, wn_date_label(.ZH, "2026-12-03"), "2026年12月3日")
	testing.expect_value(t, wn_date_label(.JA, "2026-12-03"), "2026年12月3日")
	testing.expect_value(t, wn_date_label(.KO, "2026-12-03"), "2026년 12월 3일")
	testing.expect_value(t, wn_date_label(.EN, ""), "")
}

@(test)
test_whats_new_blocks_hover_underneath :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := fmt.aprintf("%s/../build/test-homes/whats-new-hover-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}

	png, has_png := os.lookup_env("DIRI_WHATS_NEW_HOVER_PNG", context.allocator)
	defer if has_png do delete(png)
	saved_wn := g_wn
	saved_no_fetch := g_wn_no_fetch
	saved_clock := g_wn_clock
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		whats_new_close()
		g_wn = saved_wn
		g_wn_no_fetch = saved_no_fetch
		g_wn_clock = saved_clock
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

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
	move_to :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f)
	}

	f := F{w = 1280, h = 800}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1.0)
	g_wn = {}
	g_wn_no_fetch = true
	g_wn_clock = 0

	// Open Settings and then open What's New on top of it (the Settings > General flow).
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .General
	g_app.settings_scroll.content_h = 2000 // force Settings General scrollbar visible
	_ = frame(&f)
	set_g := compute_settings_geom(&g_app, f.w, f.h)
	g_vp := settings_general_vp(set_g.pane_r)

	// Baseline: with only Settings open, hovering Settings' nav rail lights it up and close offers a tooltip.
	nav1 := set_g.nav_rects[.Appearance]
	move_to(&f, nav1.x + nav1.w * 0.5, nav1.y + nav1.h * 0.5)
	for _ in 0 ..< 20 do _ = frame(&f)
	testing.expect(t, g_app.settings_nav_hover.active, "Settings nav hover works before What's New opens")
	if has_png {
		bg := f.bg; bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/01-settings-hover.png", png), f.qc, f.w, f.h, &bg[0])
	}
	move_to(&f, set_g.close_r.x + set_g.close_r.w * 0.5, set_g.close_r.y + set_g.close_r.h * 0.5)
	testing.expect(t, g_tip.cand_id != 0, "Settings close button offers tooltip when on top")

	// Open What's New over Settings.
	whats_new_open(&g_app, keep_overlays = true)
	g_wn.reduce = true
	g_wn.scale = spring_init(1)
	_ = frame(&f)
	testing.expect(t, whats_new_is_open() && behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG))

	// Hovering over Settings' nav rail behind What's New must NOT activate settings_nav_hover.
	move_to(&f, nav1.x + nav1.w * 0.5, nav1.y + nav1.h * 0.5)
	for _ in 0 ..< 25 do _ = frame(&f)
	testing.expect(t, !g_app.settings_nav_hover.active, "Settings nav hover must not activate under What's New")
	testing.expect_value(t, g_tip.cand_id, u64(0))
	if has_png {
		bg := f.bg; bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/02-whats-new-over-settings-no-hover.png", png), f.qc, f.w, f.h, &bg[0])
	}

	// Hovering over Settings' close button behind What's New must NOT offer Settings' tooltip.
	move_to(&f, set_g.close_r.x + set_g.close_r.w * 0.5, set_g.close_r.y + set_g.close_r.h * 0.5)
	testing.expect_value(t, g_tip.cand_id, u64(0))

	// Hovering over Settings' scrollbar track behind What's New must NOT wake the scrollbar hover.
	move_to(&f, g_vp.x + g_vp.w - 4.0, g_vp.y + 40.0)
	testing.expect_value(t, g_app.settings_scroll.hover_t.target, f32(0))

	// Hovering over the sidebar toggle / list behind What's New must NOT wake sidebar hover or tooltips.
	move_to(&f, 100.0, 200.0)
	testing.expect(t, !g_app.sb_hover.active, "Sidebar hover must not activate under What's New")
	testing.expect_value(t, g_tip.cand_id, u64(0))

	// What's New's own Esc button must still hover and offer its tooltip.
	esc := g_wn.close_r
	move_to(&f, esc.x + esc.w * 0.5, esc.y + esc.h * 0.5)
	testing.expect(t, g_tip.cand_id != 0, "What's New close pill still offers its tooltip")
	ck, on := whats_new_cursor(&g_app, esc.x + esc.w * 0.5, esc.y + esc.h * 0.5)
	testing.expect(t, on && ck == .Pointer, "What's New close pill still shows pointer cursor")

	// Closing What's New restores Settings hover immediately.
	whats_new_close()
	move_to(&f, nav1.x + nav1.w * 0.5, nav1.y + nav1.h * 0.5)
	testing.expect(t, g_app.settings_nav_hover.active, "Settings nav hover resumes after closing What's New")
}

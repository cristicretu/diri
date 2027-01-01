package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A real w x h 24-bit BMP of one grey.
@(private = "file")
iat_bmp :: proc(path: string, w, h: int) {
	row := (w * 3 + 3) &~ 3
	size := 54 + row * h
	b := make([]u8, size, context.temp_allocator)
	put32 :: proc(b: []u8, at: int, v: int) {
		b[at] = u8(v);b[at + 1] = u8(v >> 8);b[at + 2] = u8(v >> 16);b[at + 3] = u8(v >> 24)
	}
	b[0], b[1] = 'B', 'M'
	put32(b, 2, size)
	put32(b, 10, 54)
	put32(b, 14, 40)
	put32(b, 18, w)
	put32(b, 22, h)
	b[26] = 1
	b[28] = 24
	put32(b, 34, row * h)
	for i in 54 ..< size do b[i] = 0x80
	_ = os.write_entire_file(path, b)
}

@(private = "file")
iat_slot :: proc(path: string) -> (uv: [4]f32, ok: bool) {
	w, h: f32
	ok = diri_os_image_slot(strings.clone_to_cstring(path, context.temp_allocator), &w, &h, &uv[0], &uv[1], &uv[2], &uv[3]) == 1
	return
}

@(private = "file")
iat_overlap :: proc(a, b: [4]f32) -> bool {
	return a[0] < b[2] && b[0] < a[2] && a[1] < b[3] && b[1] < a[3]
}

// Pasting enough screenshots fills the image atlas, which then starts over at its top-left corner.
// An icon placed before that must not keep its old spot, or it shows the screenshot drawn over it
// (the sidebar's project icons turned into pasted screenshots).
@(test)
test_full_image_atlas_does_not_reuse_old_spots :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the image atlas is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	shot := fmt.tprintf("%s/shot.bmp", dir)
	iat_bmp(shot, 1200, 900) // fits under the 1280 x 960 cap in the atlas

	// Earlier tests leave the atlas half full. An icon right of the third column or under the
	// fourth row is never covered by a screenshot, so start the icon next to one in the corner.
	at_corner := false
	for i in 0 ..< 40 {
		p := fmt.tprintf("%s/lead-%d.bmp", dir, i)
		_ = os.write_entire_file(p, os.read_entire_file_from_path(shot, context.temp_allocator) or_else nil)
		uv, ok := iat_slot(p)
		if !testing.expectf(t, ok, "lead screenshot %d loads", i) do return
		if uv[0] < 0.001 && uv[1] < 0.001 {
			at_corner = true
			break
		}
	}
	if !testing.expect(t, at_corner, "a screenshot lands in the top-left corner") do return

	icon := fmt.tprintf("%s/icon.bmp", dir)
	iat_bmp(icon, 32, 32)
	icon_uv, icon_ok := iat_slot(icon)
	if !testing.expect(t, icon_ok, "icon loads") do return

	// Screenshots until one lands on the icon's spot (the 4096 atlas holds 12 of them).
	on_icon := ""
	on_icon_uv: [4]f32
	for i in 0 ..< 40 {
		p := fmt.tprintf("%s/shot-%d.bmp", dir, i)
		_ = os.write_entire_file(p, os.read_entire_file_from_path(shot, context.temp_allocator) or_else nil)
		uv, ok := iat_slot(p)
		if !testing.expectf(t, ok, "screenshot %d loads", i) do return
		if iat_overlap(uv, icon_uv) {
			on_icon = strings.clone(p, context.temp_allocator)
			on_icon_uv = uv
			break
		}
	}
	if !testing.expect(t, len(on_icon) > 0, "the atlas filled and started over") do return

	again, ok := iat_slot(icon)
	testing.expect(t, ok, "icon still loads")
	testing.expect(t, !iat_overlap(again, on_icon_uv), "the icon is read again into a free spot, not drawn from the screenshot's pixels")
	shot_uv, shot_ok := iat_slot(on_icon)
	testing.expect(t, shot_ok && shot_uv == on_icon_uv, "the newest screenshot keeps its spot")
}

// What's New draws screenshots at up to 584 x 420 pt (1168 x 840 px at 2x). The atlas must keep
// them above that instead of capping them at 512 px and stretching them soft.
@(test)
test_image_atlas_keeps_retina_resolution :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-hd-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	small := fmt.tprintf("%s/small.bmp", dir)
	large := fmt.tprintf("%s/large.bmp", dir)
	iat_bmp(small, 512, 256)
	iat_bmp(large, 1440, 928)

	su, sok := iat_slot(small)
	lu, lok := iat_slot(large)
	if !testing.expect(t, sok && lok, "both images load") do return

	// 1440 x 928 scales to 1280 x 825 in the atlas: 2.5x the 512 px image's width.
	ratio := (lu[2] - lu[0]) / (su[2] - su[0])
	testing.expectf(t, ratio > 2.4 && ratio < 2.6, "expected ~2.5x atlas width for 1440px screenshot, got %v", ratio)
}

// The atlas starts small and gets a bigger texture when it fills. Pictures already in it must look
// the same afterwards.
@(test)
test_growing_image_atlas_keeps_pictures :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-grow-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	icon := fmt.tprintf("%s/icon.bmp", dir)
	iat_bmp(icon, 32, 32)
	uv, ok := iat_slot(icon)
	if !testing.expect(t, ok, "icon loads") do return

	// Draws it and returns the PNG's bytes.
	draw :: proc(t: ^testing.T, dir, name: string, uv: [4]f32) -> []u8 {
		cap_: i32
		q := diri_os_headless_quad_buf(&cap_)
		if cap_ < 1 do return nil
		q[0] = Quad{x = 8, y = 8, w = 32, h = 32, r = 1, g = 1, b = 1, a = 1, kind = 3, u0 = uv[0], v0 = uv[1], u1 = uv[2], v1 = uv[3]}
		path := fmt.tprintf("%s/%s.png", dir, name)
		bg := [4]f32{0, 0, 0, 1}
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), 1, 48, 48, &bg[0]), path)
		return os.read_entire_file_from_path(path, context.temp_allocator) or_else nil
	}
	before := draw(t, dir, "before", uv)
	empty := draw(t, dir, "empty", {})
	testing.expect(t, len(before) > 0 && string(before) != string(empty), "the icon is drawn")

	// Two equal pictures in Changes: growing from 1024 puts the second
	// alongside the first, partly in the unused end of the original shelf.
	if diri_os_img_atlas_size() == 1024 {
		left, right := fmt.tprintf("%s/left.bmp", dir), fmt.tprintf("%s/right.bmp", dir)
		iat_bmp(left, 600, 600)
		iat_bmp(right, 600, 600)
		a, a_ok := iat_slot(left)
		b, b_ok := iat_slot(right)
		testing.expect(t, a_ok && b_ok)
		testing.expect(t, string(draw(t, dir, "left", a)) == string(draw(t, dir, "right", b)), "the resize must not erase the next upload")
	}

	// Wider than the first texture: a pasted screenshot is up to 1280.
	wide := fmt.tprintf("%s/wide.bmp", dir)
	iat_bmp(wide, 1200, 100)
	wide_uv, wide_ok := iat_slot(wide)
	testing.expect(t, wide_ok && string(draw(t, dir, "wide", wide_uv)) != string(empty), "a wide picture is drawn")

	// 600 x 500 three times: more than the first 1024 x 1024 holds, far less than the whole atlas.
	for i in 0 ..< 3 {
		p := fmt.tprintf("%s/shot-%d.bmp", dir, i)
		iat_bmp(p, 600, 500)
		_, loaded := iat_slot(p)
		testing.expectf(t, loaded, "picture %d loads", i)
	}
	testing.expect(t, diri_os_img_atlas_size() >= 2048, "it grew")
	again, still := iat_slot(icon)
	if !still || again != uv do return // an atlas other tests had filled started over
	testing.expect(t, string(draw(t, dir, "after", uv)) == string(before), "the icon looks the same in the bigger texture")
}

// The app keeps 64 pictures. More than that drops the ones nobody has drawn for a while, never one in use.
@(test)
test_image_slots_make_room :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the image atlas is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	dir := fmt.tprintf("%s/diri-slots-%d-%d", len(base) > 0 ? base : "/tmp", os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	picture :: proc(dir: string, i: int) -> string {
		p := fmt.tprintf("%s/%d.bmp", dir, i)
		iat_bmp(p, 24, 24)
		return p
	}

	kept := picture(dir, 0)
	at, ok := iat_slot(kept)
	testing.expect(t, ok, "the first one loads")
	last := false
	for i in 1 ..= 80 do _, last = iat_slot(picture(dir, i))
	testing.expect(t, !last, "80 in view at once are too many")
	time.sleep(2100 * time.Millisecond) // "a while"
	again, still := iat_slot(kept)
	testing.expect(t, still && again == at, "one still drawn stays where it was")
	for i in 100 ..< 130 {
		_, ok = iat_slot(picture(dir, i))
		testing.expectf(t, ok, "picture %d finds room", i)
	}
	again, still = iat_slot(kept)
	testing.expect(t, still && again == at, "and so it does after them")
}

// Letters and icons keep their place while the atlas does, and when there are more than it has room
// for it starts over: what is asked for again then has a place again.
@(test)
test_more_letters_than_the_atlas_holds :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the atlas is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(1.0, 1.0), "headless graphics") do return
	defer diri_os_headless_init(2.0, 1.0)

	from := diri_os_atlas_gen()
	kept: [len(UI_Icon)]Glyph
	placed := 0
	for size := f32(4); diri_os_atlas_gen() == from; size += 0.125 {
		if !testing.expectf(t, size < 128, "%d icons fit without starting over", placed) do return
		for id in 0 ..< len(UI_Icon) {
			g: Glyph
			if !testing.expect(t, diri_os_ui_icon(i32(id), size, &g)) do return
			placed += 1
			if size == 4 do kept[id] = g
		}
		if diri_os_atlas_gen() != from do break
		for id in 0 ..< len(UI_Icon) { // the first ones, among all that came since
			g: Glyph
			_ = diri_os_ui_icon(i32(id), 4, &g)
			if !testing.expect_value(t, g, kept[id]) do return
		}
	}
	again, twice: Glyph
	testing.expect(t, diri_os_ui_icon(0, 4, &again) && diri_os_ui_icon(0, 4, &twice))
	testing.expect_value(t, twice, again)
	testing.expect(t, again.w == kept[0].w && again.h == kept[0].h)
	testing.expectf(t, placed > 1000, "only %d fitted", placed)
}

// Active images drawn on screen (chat thumbnails + sidebar project icon) must never drop back to
// loading (0) and flash placeholders when cold screenshots fill and compact the atlas.
@(test)
test_image_atlas_keeps_active_images_when_full :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
	defer _ = diri_os_headless_init(2.0, 1.0) // restore inline image decoding for later tests

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-active-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	active_a := fmt.tprintf("%s/active-a.bmp", dir)
	active_b := fmt.tprintf("%s/active-b.bmp", dir)
	active_icon := fmt.tprintf("%s/active-icon.bmp", dir)
	iat_bmp(active_a, 1200, 900)
	iat_bmp(active_b, 1200, 900)
	iat_bmp(active_icon, 64, 64)

	shot := fmt.tprintf("%s/cold.bmp", dir)
	iat_bmp(shot, 1200, 900)
	shot_bytes := os.read_entire_file_from_path(shot, context.temp_allocator) or_else nil

	diri_os_headless_frame_tick()
	_, ok_a := iat_slot(active_a)
	_, ok_b := iat_slot(active_b)
	_, ok_i := iat_slot(active_icon)
	if !testing.expect(t, ok_a && ok_b && ok_i, "active images load") do return

	// Push 30 cold 1200x900 screenshots across frames (forcing multiple compactions).
	// After each cold load, switch to async mode to prove active images stay resident (1)
	// and never fall back to async reload (0 = placeholder flash).
	for k in 0 ..< 30 {
		diri_os_headless_frame_tick()
		diri_os_headless_images_async()
		uva, ha := iat_slot(active_a)
		uvb, hb := iat_slot(active_b)
		uvi, hi := iat_slot(active_icon)
		testing.expectf(t, ha && hb && hi, "frame %d: active images must not flash to placeholder", k)
		testing.expect(t, !iat_overlap(uva, uvb) && !iat_overlap(uva, uvi) && !iat_overlap(uvb, uvi), "active images keep disjoint UVs")

		_ = diri_os_headless_init(2.0, 1.0)
		p := fmt.tprintf("%s/cold-%d.bmp", dir, k)
		_ = os.write_entire_file(p, shot_bytes)
		_, ok := iat_slot(p)
		if !testing.expectf(t, ok, "cold screenshot %d loads", k) do return

		diri_os_headless_images_async()
		uva2, ha2 := iat_slot(active_a)
		uvb2, hb2 := iat_slot(active_b)
		uvi2, hi2 := iat_slot(active_icon)
		testing.expectf(t, ha2 && hb2 && hi2, "after cold %d: active images must stay ready without re-decoding", k)
		testing.expect(t, !iat_overlap(uva2, uvb2) && !iat_overlap(uva2, uvi2) && !iat_overlap(uvb2, uvi2), "disjoint UVs after compaction")
	}
}

// More than 12 large screenshots visible together (e.g. a chat thread or split pane with many
// thumbnails) must not thrash: on macOS the atlas grows vertically to hold the active working set.
@(test)
test_image_atlas_grows_for_large_active_working_set :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	defer _ = diri_os_headless_init(2.0, 1.0)

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-grow-active-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	shot := fmt.tprintf("%s/base.bmp", dir)
	iat_bmp(shot, 1200, 900)
	shot_bytes := os.read_entire_file_from_path(shot, context.temp_allocator) or_else nil

	N :: 15
	paths: [N]string
	for i in 0 ..< N {
		paths[i] = fmt.tprintf("%s/vis-%d.bmp", dir, i)
		_ = os.write_entire_file(paths[i], shot_bytes)
	}

	for _ in 0 ..< 2 {
		diri_os_headless_frame_tick()
		for i in 0 ..< N {
			_, ok := iat_slot(paths[i])
			if !testing.expectf(t, ok, "active image %d loads", i) do return
		}
	}

	diri_os_headless_images_async()
	diri_os_headless_frame_tick()
	uvs: [N][4]f32
	for i in 0 ..< N {
		uv, ok := iat_slot(paths[i])
		if !testing.expectf(t, ok, "active image %d stays resident without thrashing", i) do return
		uvs[i] = uv
	}
	for i in 0 ..< N {
		for j in i + 1 ..< N {
			testing.expectf(t, !iat_overlap(uvs[i], uvs[j]), "active images %d and %d must not overlap", i, j)
		}
	}
}

// End-to-end UI regression through app_frame: chat attachment thumbnails and the sidebar project
// icon must stay rendered (not flash back to File_06 / monogram placeholders) when background
// Retina screenshots overflow the 4096x4096 image atlas. DIRI_ATLAS_PNG=<dir> writes the post-wrap
// window frame for visual inspection.
@(test)
test_image_atlas_chat_thumbnails_stay_rendered_on_wrap :: proc(t: ^testing.T) {
	img1 := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	img2 := fmt.aprintf("%s/../../docs/images/website-release-downloads.png", #directory)
	icon_src := fmt.aprintf("%s/../assets/icon.png", #directory)
	defer {delete(img1); delete(img2); delete(icon_src)}
	if !os.exists(img1) || !os.exists(img2) || !os.exists(icon_src) do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/atlas-chat-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}

	prev_picons := g_project_icons
	defer {
		g_project_icons = prev_picons
		diri_os_wake_owner_only(false)
		_ = diri_os_headless_init(2.0, 1.0)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	png_dir, has_png := os.lookup_env("DIRI_ATLAS_PNG", context.allocator)
	defer if has_png do delete(png_dir)
	if has_png do _ = os.make_directory_all(png_dir)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	proj := fmt.tprintf("%s/diri", home)
	_ = os.make_directory_all(proj)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)

	// The paths go in as JSON strings: on Windows they hold backslashes, which a bare %s turns into
	// escapes the parser stops at, so the group path no longer matched the icon's key.
	pj := strings.builder_make(context.temp_allocator)
	json_write_str(&pj, proj)
	proj_json := strings.to_string(pj)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-atlas"}},"groups":[{{"name":"diri","path":%s}}],"threads":[`, proj_json)
	fmt.sbprintf(&b, `{{"id":"t-atlas","group_idx":0,"title":"Image atlas stability","cwd":%s,"model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, proj_json, diri_now_unix())
	strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Check the diagnostics panel spacing in this screenshot.","attachments":[`)
	json_write_str(&b, img1)
	strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"The header padding is 4 px tighter than the sidebar. I updated it to match.","steps":[]},{"from_user":true,"model_id":"claude-opus-5-5","text":"Does the downloads page look aligned now too?","attachments":[`)
	json_write_str(&b, img2)
	strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":"Yes, both columns align on the 8 px grid and the download cards keep their aspect ratio.","steps":[]}]}`)
	fmt.sbprintf(&b, `,{{"id":"t-other","group_idx":0,"title":"Release notes","cwd":%s,"model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Draft notes for this release.","steps":[]}}]}}]}}`, proj_json, diri_now_unix() - 120)

	state_path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-atlas" do select_agent(&g_app, ai)

	// Seed the sidebar project icon entry pointing directly at the repo's app icon PNG so it draws
	// through the shared image atlas without waiting on a background repo scan.
	g_project_icons = {job = -1}
	g_project_icons.count = 1
	// Keyed by the group path as loaded: on Windows the store turns its backslashes into slashes.
	if !testing.expect(t, len(g_app.client.state.groups) == 1) do return
	g_project_icons.entries[0] = {key = project_icon_key(g_app.client.state.groups[0].path), state = .Uploading}
	copy(g_project_icons.entries[0].png[:], icon_src)

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32
	W :: f32(1180)
	H :: f32(760)

	step_frame :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32) {
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, W, H, 1.0 / 60, quads, qcap, qc, bg, dark, ime)
	}
	count_img_quads :: proc(quads: [^]Quad, qc: i32) -> (thumbs, sidebar_icons: int) {
		for q in quads[:qc] {
			if q.kind != 3 do continue
			if q.x > 244 && q.w >= 40 && q.h >= 40 do thumbs += 1
			else if q.x < 244 && q.w >= 12 && q.h >= 12 && q.w <= 32 do sidebar_icons += 1
		}
		return
	}

	// Settle the chat so both attachment thumbnails and the sidebar project icon are in the atlas.
	for _ in 0 ..< 16 do step_frame(quads, qcap, &qc, &bg, &dark, &ime)
	t0, s0 := count_img_quads(quads, qc)
	if !testing.expectf(t, t0 >= 2 && s0 >= 1, "initial frame draws 2 thumbnails and 1 project icon, got thumbs=%d icons=%d (icon entries=%d, first=%v, key match=%v, group path=%q)", t0, s0, g_project_icons.count, g_project_icons.entries[0].state, len(g_app.client.state.groups) > 0 && g_project_icons.entries[0].key == project_icon_key(g_app.client.state.groups[0].path), len(g_app.client.state.groups) > 0 ? g_app.client.state.groups[0].path : "") {
		for q in quads[:qc] do if q.kind == 3 do fmt.eprintfln("image quad x=%v y=%v w=%v h=%v", q.x, q.y, q.w, q.h)
		return
	}

	// Load 16 offscreen 1200x900 screenshots one per frame to overflow the 4096x4096 image atlas.
	// Note: app_frame resets context.temp_allocator each frame, so keep these on context.allocator.
	cold_dir := fmt.aprintf("%s/cold", home)
	defer delete(cold_dir)
	_ = os.make_directory_all(cold_dir)
	cold_base := fmt.aprintf("%s/base.bmp", cold_dir)
	defer delete(cold_base)
	iat_bmp(cold_base, 1200, 900)
	cold_bytes := os.read_entire_file_from_path(cold_base, context.allocator) or_else nil
	defer delete(cold_bytes)

	min_thumbs := t0
	min_icons := s0
	wrote_shot := false
	for k in 0 ..< 16 {
		// Decode the offscreen screenshot inline (like a background decode finishing between frames).
		_ = diri_os_headless_init(2.0, 1.0)
		p := fmt.tprintf("%s/shot-%d.bmp", cold_dir, k)
		_ = os.write_entire_file(p, cold_bytes)
		_, ok := iat_slot(p)
		if !testing.expectf(t, ok, "cold screenshot %d loads", k) do return

		// Draw the very next frame in live async mode: active thumbnails & sidebar icon must stay ready.
		diri_os_headless_images_async()
		step_frame(quads, qcap, &qc, &bg, &dark, &ime)
		t1, s1 := count_img_quads(quads, qc)
		if t1 < min_thumbs do min_thumbs = t1
		if s1 < min_icons do min_icons = s1
		if has_png && (!wrote_shot && (t1 < 2 || s1 < 1 || k == 15)) {
			out_bg := bg
			out_bg[3] = 1
			out_path := fmt.tprintf("%s/after-atlas-wrap.png", png_dir)
			_ = diri_os_headless_render_png(strings.clone_to_cstring(out_path, context.temp_allocator), qc, W, H, &out_bg[0])
			wrote_shot = true
		}
	}

	testing.expectf(t, min_thumbs >= 2, "chat attachment thumbnails must stay rendered across atlas wrap, lowest=%d", min_thumbs)
	testing.expectf(t, min_icons >= 1, "sidebar project icon must stay rendered across atlas wrap, lowest=%d", min_icons)
}

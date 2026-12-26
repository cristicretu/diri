package diri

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

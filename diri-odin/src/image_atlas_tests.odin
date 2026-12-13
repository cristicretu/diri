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
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu) // the image atlas is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-atlas-%d-%d", base, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)

	icon := fmt.tprintf("%s/icon.bmp", dir)
	iat_bmp(icon, 32, 32)
	icon_uv, icon_ok := iat_slot(icon)
	if !testing.expect(t, icon_ok, "icon loads") do return

	// Screenshots until one lands on the icon's spot (the atlas holds about 15 of them).
	shot := fmt.tprintf("%s/shot.bmp", dir)
	iat_bmp(shot, 1200, 900) // scaled to 512 x 384 in the atlas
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

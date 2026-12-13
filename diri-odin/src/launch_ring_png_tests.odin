package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// PNGs: odin test ... -define:RING_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_launch_ring_png
// The ring in both themes: nothing chosen, a slice chosen, and frames of its opening for a GIF.
RING_PNG_OUT :: #config(RING_PNG_OUT, "")
RING_PNG_FRAMES :: 12

@(test)
test_launch_ring_png :: proc(t: ^testing.T) {
	when RING_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	W, H :: f32(420), f32(320)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(RING_PNG_OUT)
	g_marks_still = false
	defer g_ring = Ring_Press{hovered = -1, chosen = -1}

	lead := [3]Launcher_Item{
		{kind = .Gui_Chat, id = "gui:chat", label = "New chat"},
		{kind = .Tui_Agent, tui_agent = .Claude, id = "tui:claude", label = "Claude Code"},
		{kind = .Tui_Agent, tui_agent = .Codex, id = "tui:codex", label = "Codex"},
	}
	tools := [3]Launcher_Item{
		{kind = .Terminal, id = "tool:terminal", label = "Terminal"},
		{kind = .Notes, id = "tool:notes", label = "Notes"},
		{kind = .Browser, id = "tool:browser", label = "Browser"},
	}
	items: [RING_MAX]Launcher_Item
	n := ring_arrange(lead[:], tools[:], &items)

	shot :: proc(t: ^testing.T, dark: bool, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		_ = ring_draw(&dl, &g_app, &th, 0)
		bg := th.surfaces[0]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}
	settled := ring_now() - 10
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		g_ring = Ring_Press{hovered = -1, chosen = -1}
		ring_open(&g_ring, W / 2, H / 2, items[:n], -1, W / 2, H / 2, settled)
		g_ring.group = -1
		shot(t, dark, fmt.tprintf("%s/open-%s.png", RING_PNG_OUT, theme))
		_ = ring_track(&g_ring, W / 2 + 70, H / 2 + 40, settled) // toward four o'clock: Codex
		g_ring.glide_at = settled
		shot(t, dark, fmt.tprintf("%s/chosen-%s.png", RING_PNG_OUT, theme))
	}
	for i in 0 ..< RING_PNG_FRAMES {
		now := ring_now()
		g_ring = Ring_Press{hovered = -1, chosen = -1}
		ring_open(&g_ring, W / 2, H / 2, items[:n], -1, W / 2, H / 2, now - RING_APPEAR_SEC * f64(i) / f64(RING_PNG_FRAMES - 1))
		shot(t, true, fmt.tprintf("%s/appear-%02d.png", RING_PNG_OUT, i))
	}
}

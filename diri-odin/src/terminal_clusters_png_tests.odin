package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Optional picture of issue #1602: DIRI_THAI_PNG=<dir> renders Thai mixed with English the way a CLI
// prints it (already wrapped to the terminal's width, marks counted as no column) and writes
// thai.png.
@(test)
test_thai_marks_png :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_THAI_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/thai-png-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(png)
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	app_init()
	g_app.onboarding.active = false
	term_font_set(14)
	term_font_set_family("")

	// What the CLI wrote: lines it measured as at most COLS wide.
	COLS :: 58
	lines := []string{
		"Gemini คือตระกูลโมเดล AI แบบ multimodal ของ Google",
		"รวมถึงชื่อแบรนด์ของผลิตภัณฑ์และแพลตฟอร์ม AI หลักของ Google ด้วย",
		"",
		"1. ตระกูลโมเดล AI (Gemini Models) — โมเดลที่ออกแบบมาให้เข้าใจ",
		"และสร้างข้อมูลได้หลายรูปแบบตั้งแต่ต้น (ข้อความ, โค้ด, รูปภาพ,",
		"เสียง, วิดีโอ) มีหลายรุ่นย่อยตามลักษณะงาน",
		"2. แพลตฟอร์มสำหรับนักพัฒนาและองค์กร — เช่น Gemini API (ผ่าน",
		"Google AI Studio), Vertex AI, และแพลตฟอร์มสำหรับสร้างและรัน",
		"AI agent บน Google Cloud",
	}
	sb := strings.builder_make(context.temp_allocator)
	for ln, i in lines {
		if i > 0 do strings.write_string(&sb, "\r\n")
		strings.write_string(&sb, ln)
	}
	ts := term_session_create(COLS, 14, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)strings.to_string(sb))
	ts.cursor_visible = false

	th := theme_build(.Neutral, true, false)
	bg := surface_color(&th, 1); bg[3] = 1
	cell_w := term_compute_viewport_metrics(Rect{0, 0, 1000, 300}).cell_w
	tw := f32(COLS) * cell_w + 120
	tht := f32(300)
	dl := Draw_List{quads = quads, cap = cap, count = 0}
	draw_rect(&dl, Rect{0, 0, tw, tht}, bg, 0)
	_ = draw_terminal_pane(&dl, ts, Rect{16, 14, tw - 32, tht - 28}, false, &th, 0)
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/thai.png", png), dl.count, tw, tht, &bg[0])
}

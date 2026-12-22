package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_browser_viewport_preset_geometry :: proc(t: ^testing.T) {
	avail := Rect{260, 82, 1200, 1100}

	// 1. Fill returns the full available rect unframed.
	f_r, _, _, f_framed := browser_compute_viewport_rect(avail, .Fill, false)
	testing.expect(t, !f_framed, "Fill must not be framed")
	testing.expect_value(t, f_r, avail)

	// 2. Mobile portrait (390 x 844) centered inside large pane.
	mp_r, mp_tw, mp_th, mp_framed := browser_compute_viewport_rect(avail, .Mobile, false)
	testing.expect(t, mp_framed, "Mobile must be framed")
	testing.expect_value(t, mp_tw, f32(390))
	testing.expect_value(t, mp_th, f32(844))
	testing.expect_value(t, mp_r.w, f32(390))
	testing.expect_value(t, mp_r.h, f32(844))
	testing.expect(t, abs((mp_r.x + mp_r.w * 0.5) - (avail.x + avail.w * 0.5)) <= 1.0, "Mobile portrait horizontally centered")
	testing.expect(t, (avail.y + avail.h) - (mp_r.y + mp_r.h) >= 20.0, "Mobile portrait leaves room for dimension label")

	// 3. Mobile landscape swaps to 844 x 390.
	ml_r, ml_tw, ml_th, _ := browser_compute_viewport_rect(avail, .Mobile, true)
	testing.expect_value(t, ml_tw, f32(844))
	testing.expect_value(t, ml_th, f32(390))
	testing.expect_value(t, ml_r.w, f32(844))
	testing.expect_value(t, ml_r.h, f32(390))

	// 4. Tablet portrait (768 x 1024) & landscape (1024 x 768).
	tp_r, tp_tw, tp_th, tp_framed := browser_compute_viewport_rect(avail, .Tablet, false)
	testing.expect(t, tp_framed, "Tablet must be framed")
	testing.expect_value(t, tp_tw, f32(768))
	testing.expect_value(t, tp_th, f32(1024))
	testing.expect_value(t, tp_r.w, f32(768))
	testing.expect_value(t, tp_r.h, f32(1024))

	tl_r, tl_tw, tl_th, _ := browser_compute_viewport_rect(avail, .Tablet, true)
	testing.expect_value(t, tl_tw, f32(1024))
	testing.expect_value(t, tl_th, f32(768))
	testing.expect_value(t, tl_r.w, f32(1024))
	testing.expect_value(t, tl_r.h, f32(768))

	// 5. Clamping when pane is smaller than preset (e.g. Tablet in a 420 x 500 split pane).
	small := Rect{100, 50, 420, 500}
	cl_r, _, _, cl_framed := browser_compute_viewport_rect(small, .Tablet, false)
	testing.expect(t, cl_framed, "Clamped preset stays framed")
	testing.expect(t, cl_r.x >= small.x, "Clamped left edge stays inside pane")
	testing.expect(t, cl_r.y >= small.y, "Clamped top edge stays inside pane")
	testing.expect(t, cl_r.x + cl_r.w <= small.x + small.w, "Clamped right edge stays inside pane")
	testing.expect(t, cl_r.y + cl_r.h <= small.y + small.h, "Clamped bottom edge stays inside pane")
	testing.expect(t, cl_r.w < 420 && cl_r.h < 500, "Clamped rect preserves margin inside pane")

	// 6. Dimension labels.
	dbuf: [32]u8
	testing.expect_value(t, browser_viewport_dim_label(.Fill, false, dbuf[:]), "")
	testing.expect_value(t, browser_viewport_dim_label(.Mobile, false, dbuf[:]), "390 × 844")
	testing.expect_value(t, browser_viewport_dim_label(.Mobile, true, dbuf[:]), "844 × 390")
	testing.expect_value(t, browser_viewport_dim_label(.Tablet, false, dbuf[:]), "768 × 1024")
	testing.expect_value(t, browser_viewport_dim_label(.Tablet, true, dbuf[:]), "1024 × 768")
}

@(test)
test_browser_picker_payload_parse_and_format :: proc(t: ^testing.T) {
	// 1. Element payload with backticks, newlines, and oversized text/HTML.
	long_text := strings.repeat("A", BROWSER_PICK_TEXT_MAX + 60, context.temp_allocator)
	long_html := strings.concatenate({"<button class=\"btn\">```danger``` ", strings.repeat("x", BROWSER_PICK_HTML_MAX + 80, context.temp_allocator), "</button>"}, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"kind":"element","url":"http://localhost:5173/settings","selector":`)
	json_write_str(&sb, "main > button.save`hack`")
	strings.write_string(&sb, `,"tag":"BUTTON","text":`)
	json_write_str(&sb, long_text)
	strings.write_string(&sb, `,"html":`)
	json_write_str(&sb, long_html)
	strings.write_string(&sb, `,"rect":{"x":42,"y":128,"w":140,"h":36},"image_path":"/tmp/crop.png"}`)
	raw_el := strings.to_string(sb)
	p, ok := browser_parse_picker_payload(raw_el)
	testing.expect(t, ok, "valid element payload should parse")
	testing.expect(t, !p.cancelled)
	testing.expect_value(t, p.kind, "element")
	testing.expect_value(t, p.tag, "button")
	testing.expect_value(t, p.x, 42)
	testing.expect_value(t, p.y, 128)
	testing.expect_value(t, p.w, 140)
	testing.expect_value(t, p.h, 36)
	testing.expect_value(t, p.image_path, "/tmp/crop.png")

	md, who := browser_format_picker_quote(p)
	testing.expect_value(t, who, "localhost:5173")
	testing.expect(t, strings.contains(md, "Element `main > button.save'hack'` (140×36 at 42, 128)"), "selector backticks escaped and dimensions included")
	testing.expect(t, strings.contains(md, "URL: http://localhost:5173/settings"), "URL included")
	testing.expect(t, strings.contains(md, "…\""), "oversized text truncated with ellipsis")
	testing.expect(t, strings.contains(md, "'''danger'''"), "triple backticks inside HTML escaped so fence stays valid")
	testing.expect(t, strings.has_suffix(md, "…\n```"), "oversized HTML truncated and fenced cleanly")

	// 2. Region annotation payload with note.
	raw_reg := `{"kind":"region","url":"https://app.example.com/home","note":"Tighten header padding","rect":{"x":12,"y":24,"w":320,"h":180},"image_path":"/tmp/reg.png"}`
	pr, okr := browser_parse_picker_payload(raw_reg)
	testing.expect(t, okr, "valid region payload should parse")
	testing.expect_value(t, pr.kind, "region")
	rmd, rwho := browser_format_picker_quote(pr)
	testing.expect_value(t, rwho, "app.example.com")
	testing.expect(t, strings.contains(rmd, "Region on https://app.example.com/home (320×180 at 12, 24)"), "region URL and coords formatted")
	testing.expect(t, strings.contains(rmd, "Note: Tighten header padding"), "region note included")

	// 3. Cancelled & invalid payloads.
	pc, okc := browser_parse_picker_payload(`{"cancelled":true}`)
	testing.expect(t, okc && pc.cancelled, "cancelled payload recognized")
	cmd, cwho := browser_format_picker_quote(pc)
	testing.expect_value(t, cmd, "")
	testing.expect_value(t, cwho, "")

	_, ok_bad := browser_parse_picker_payload("not json")
	testing.expect(t, !ok_bad, "invalid JSON rejected")
}

@(test)
test_browser_picker_attaches_chip_and_crop_to_composer :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()

	composer_quotes_clear()
	defer composer_quotes_clear()

	app := new(App_State)
	defer {
		composer_clear_attachments(app)
		delete(app.composer_attachments)
		free(app)
	}

	// Create a real temp PNG path inside TEST_TMP (never touches ~/.diri-odin).
	img_path := fmt.tprintf("%s/diri_picker_test_%d.png", TEST_TMP, os.get_pid())
	_ = os.write_entire_file(img_path, []u8{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	defer os.remove(img_path)

	p := Browser_Picker_Payload{
		kind       = "region",
		url        = "http://localhost:3000/login",
		note       = "Button alignment off by 4px",
		x          = 10,
		y          = 20,
		w          = 200,
		h          = 80,
		image_path = img_path,
	}
	quote, who := browser_format_picker_quote(p)
	testing.expect(t, browser_attach_to_chat(app, nil, quote, who, p.image_path), "it should attach to the composer")
	testing.expect_value(t, g_cq.n, 1)
	testing.expect_value(t, g_cq.q[0].who, "localhost:3000")
	testing.expect(t, strings.contains(g_cq.q[0].text, "Button alignment off by 4px"))
	testing.expect_value(t, len(app.composer_attachments), 1)
	testing.expect_value(t, app.composer_attachments[0], img_path)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)

	// Nothing marked: the composer stays as it is.
	testing.expect(t, !browser_attach_to_chat(app, nil, "", "", ""))
	testing.expect_value(t, g_cq.n, 1)
}

@(test)
test_browser_dev_server_stop_safety_guard :: proc(t: ^testing.T) {
	// 1. Pure safety guard rejects invalid, init, self, and foreign-UID PIDs.
	testing.expect(t, !browser_stop_pid_allowed(-5, 500, 501, 501), "negative PID rejected")
	testing.expect(t, !browser_stop_pid_allowed(0, 500, 501, 501), "PID 0 rejected")
	testing.expect(t, !browser_stop_pid_allowed(1, 500, 501, 501), "PID 1 (launchd/init) rejected")
	testing.expect(t, !browser_stop_pid_allowed(500, 500, 501, 501), "self PID rejected")
	testing.expect(t, !browser_stop_pid_allowed(900, 500, 0, 501), "root-owned PID rejected for non-root user")
	testing.expect(t, !browser_stop_pid_allowed(900, 500, 502, 501), "other user's PID rejected")
	testing.expect(t, !browser_stop_pid_allowed(900, 500, -1, 501), "unknown UID rejected")
	testing.expect(t, browser_stop_pid_allowed(900, 500, 501, 501), "valid same-user PID allowed")

	// 2. Native C safety guard refuses invalid / init / self PIDs.
	testing.expect_value(t, diri_proc_stop_owned(-1), i32(0))
	testing.expect_value(t, diri_proc_stop_owned(0), i32(0))
	testing.expect_value(t, diri_proc_stop_owned(1), i32(0))
	testing.expect_value(t, diri_proc_stop_owned(i32(os.get_pid())), i32(0))

	// 3. Live test on a harmless user-owned child process (POSIX).
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		argv := [?]cstring{"/bin/sleep", "30", nil}
		pid, out_fd, err_fd: i32
		rc := diri_proc_spawn_argv(raw_data(argv[:]), nil, &pid, &out_fd, &err_fd)
		if out_fd >= 0 do diri_fd_close(out_fd)
		if err_fd >= 0 do diri_fd_close(err_fd)
		testing.expect(t, rc == 0 && pid > 1, "spawned temporary sleep child")
		if rc == 0 && pid > 1 {
			saved_bsug := g_bsug
			defer g_bsug = saved_bsug
			g_bsug = {}
			g_bsug.running[0] = Browser_Suggestion{kind = .Running, port = 5173, pid = pid}
			g_bsug.running_n = 1
			// Keep in_flight = true so browser_stop_dev_server doesn't launch background lsof during unit test.
			g_bsug.in_flight = true

			stopped := browser_stop_dev_server(pid, "")
			testing.expect(t, stopped, "SIGTERM delivered to user-owned child process")
			testing.expect_value(t, g_bsug.running_n, 0)

			// Reap child cleanly so zero zombies remain.
			exited := false
			for _ in 0 ..< 40 {
				code: i32
				w := diri_proc_wait_nonblock(pid, &code)
				if w != 0 {
					exited = true
					break
				}
				diri_sleep_ms(15)
			}
			if !exited {
				diri_proc_kill_group(pid)
			}
			testing.expect(t, exited, "stopped child process terminated promptly")
		}
	}

	// 4. Stop button hit-test on new-tab page takes precedence over opening the row.
	bt: Browser_Tab_State
	browser_tab_init(&bt, "")
	bt.sug_count = 1
	bt.sug[0] = Browser_Suggestion{kind = .Running, port = 3000, pid = 4242}
	bt.sug_rects[0] = Rect{100, 140, 400, 30}
	bt.sug_stop_rects[0] = Rect{440, 144, 54, 22}
	g := compute_browser_toolbar_geom(Rect{0, 0, 900, 600})
	testing.expect_value(t, browser_page_hit_test(g, &bt, 460, 155), Browser_Toolbar_Action.Stop_Server)
	testing.expect_value(t, browser_page_hit_test(g, &bt, 200, 155), Browser_Toolbar_Action.Open_Suggestion)
}

@(test)
test_browser_toolbar_polish_controls :: proc(t: ^testing.T) {
	vp := Rect{260, 44, 900, 700}
	g := compute_browser_toolbar_geom(vp, .Default, true)

	testing.expect(t, g.url_r.x + g.url_r.w < g.servers_r.x, "url pill left of servers")
	testing.expect(t, g.servers_r.x + g.servers_r.w < g.annot_r.x, "servers left of annotate")
	testing.expect(t, g.annot_r.x + g.annot_r.w < g.vp_r.x, "annotate left of viewport")
	testing.expect(t, g.vp_r.x + g.vp_r.w < g.rotate_r.x, "viewport left of rotate")
	testing.expect(t, g.rotate_r.x + g.rotate_r.w < g.ext_r.x, "rotate left of external")

	bt: Browser_Tab_State
	browser_tab_init(&bt, "http://localhost:3000")
	bt.vp_preset = .Mobile
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.servers_r.x + 10, g.servers_r.y + 10), Browser_Toolbar_Action.Open_Servers_Menu)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.annot_r.x + 10, g.annot_r.y + 10), Browser_Toolbar_Action.Annotate)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.vp_r.x + 10, g.vp_r.y + 10), Browser_Toolbar_Action.Open_Viewport_Menu)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.rotate_r.x + 10, g.rotate_r.y + 10), Browser_Toolbar_Action.Rotate_Viewport)

	// On an empty tab there is no page to mark up; the servers are still a press away.
	bt_empty: Browser_Tab_State
	browser_tab_init(&bt_empty, "")
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt_empty, g.servers_r.x + 10, g.servers_r.y + 10), Browser_Toolbar_Action.Open_Servers_Menu)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt_empty, g.annot_r.x + 10, g.annot_r.y + 10), Browser_Toolbar_Action.None)
}

// ── Headless 2× Metal Visual PR Screenshots (Dark + Light) ───────────────────

BROWSER_POLISH_PNG_OUT :: #config(BROWSER_POLISH_PNG_OUT, "")

@(private = "file")
bp_draw_mock_page :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, compact: bool, radius: f32 = 0.0) {
	if r.w < 40 || r.h < 40 do return
	old := clip_push(dl, r)
	defer dl.clip = old
	bg := th.dark ? rgba_hex(0x131315) : rgba_hex(0xFFFFFF)
	card := th.dark ? rgba_hex(0x1C1C1F) : rgba_hex(0xF6F6F8)
	draw_rect(dl, r, bg, radius)
	if radius > 0 do draw_rect(dl, Rect{r.x, r.y, r.w, min(radius, r.h)}, bg, 0)

	pad: f32 = compact ? 14.0 : 20.0
	y := r.y + pad
	draw_text_ellipsized(dl, "Settings", r.x + pad, Rect{r.x + pad, y, r.w - pad * 2, 22}, r.w - pad * 2, compact ? 14.0 : 16.0, th.text, .Medium)
	y += compact ? 28.0 : 34.0
	draw_rect(dl, Rect{r.x + pad, y, r.w - pad * 2, 1.0}, th.border)
	y += 14.0

	// Subtle settings row card
	row_h: f32 = compact ? 54.0 : 66.0
	rr := Rect{r.x + pad, y, r.w - pad * 2, row_h}
	draw_rect(dl, rr, card, 8.0, th.border, 1.0)
	draw_text_ellipsized(dl, "Notifications", rr.x + 12, Rect{rr.x + 12, rr.y + 10, rr.w - 24, 18}, rr.w - 24, 12.5, th.text, .Medium)
	draw_text_ellipsized(dl, "Email digest when builds finish", rr.x + 12, Rect{rr.x + 12, rr.y + 28, rr.w - 24, 18}, rr.w - 24, 11.5, th.text_muted, .Regular)
	y += row_h + 14.0

	// Primary action button (what the element picker highlights)
	btn := Rect{r.x + pad, y, min(140.0, r.w - pad * 2), 34.0}
	draw_rect(dl, btn, th.primary_bg, 8.0)
	draw_text_center(dl, "Save changes", btn, 12.5, th.primary_fg, .Medium)
}

@(test)
test_browser_polish_png :: proc(t: ^testing.T) {
	when BROWSER_POLISH_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory_all(BROWSER_POLISH_PNG_OUT)

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	saved_app := new(App_State)
	saved_app^ = g_app
	saved_vp := g_browser_vp_menu
	saved_bsug := g_bsug
	defer {
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		g_app = saved_app^
		free(saved_app)
		g_browser_vp_menu = saved_vp
		g_bsug = saved_bsug
	}

	g_app.size_tier = .Default
	sm := size_metrics(.Default)

	// Generate theme-matched real cropped element PNGs for the composer attachment strip.
	crop_dark := fmt.tprintf("%s/_element_crop_dark.png", BROWSER_POLISH_PNG_OUT)
	crop_light := fmt.tprintf("%s/_element_crop_light.png", BROWSER_POLISH_PNG_OUT)
	defer {
		os.remove(crop_dark)
		os.remove(crop_light)
	}
	for cv in ([2]struct{ path: string, dark: bool }{{crop_dark, true}, {crop_light, false}}) {
		th := theme_build(.Neutral, cv.dark, false)
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, 180, 72}}
		pbg := cv.dark ? rgba_hex(0x131315) : rgba_hex(0xFFFFFF)
		draw_rect(&dl, Rect{0, 0, 180, 72}, pbg, 0)
		btn := Rect{20, 19, 140, 34}
		draw_rect(&dl, btn, th.primary_bg, 8.0)
		draw_text_center(&dl, "Save changes", btn, 12.5, th.primary_fg, .Medium)
		_ = diri_os_headless_render_png(strings.clone_to_cstring(cv.path, context.temp_allocator), dl.count, 180, 72, &pbg[0])
		w, h, u0, v0, u1, v1: f32
		cp := strings.clone_to_cstring(cv.path, context.temp_allocator)
		for _ in 0 ..< 15 {
			if diri_os_image_slot(cp, &w, &h, &u0, &v0, &u1, &v1) == 1 do break
			diri_os_headless_run_loop(0.02)
		}
	}

	themes := [2]struct{ name: string, dark: bool, crop: string }{{"dark", true, crop_dark}, {"light", false, crop_light}}

	for tv in themes {
		th := theme_build(.Neutral, tv.dark, false)
		bg := th.surfaces[0]
		bg[3] = 1.0

		// 1. Viewport presets + Mobile framed viewport + open Viewport dropdown menu
		{
			W, H :: f32(960), f32(680)
			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			sheet := Rect{16, 16, W - 32, H - 32}
			draw_surface(&dl, sheet, 1, 14.0, &th, 0)

			bt := &g_app.browsers[0]
			g_app.browser_used[0] = true
			browser_tab_init(bt, "http://localhost:3000/settings")
			bt.can_go_back = true
			bt.vp_preset = .Mobile
			bt.vp_landscape = false

			geom, _ := draw_browser_toolbar(&dl, sheet, bt, true, &th, .Default, -1, -1, false, 0)
			bp_draw_mock_page(&dl, geom.page_r, &th, true)

			// Open Viewport dropdown menu anchored under vp_r
			rows := browser_vp_menu_row_count(bt)
			mh := f32(rows) * BROWSER_VP_ROW_H + 12.0 + 7.0
			g_browser_vp_menu = Browser_Vp_Menu_State{
				anchor_r = geom.vp_r,
				popup_r  = anchor_popup(geom.vp_r, BROWSER_VP_MENU_W, mh, W, H),
				slot     = 0,
			}
			browser_vp_menu_draw(&dl, &g_app, 3, 1.0, &th)

			path := fmt.tprintf("%s/browser-viewport-%s.png", BROWSER_POLISH_PNG_OUT, tv.name)
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}

		// 2. Element picker & region annotation attached composer context chip + crop thumbnail
		{
			W, H :: f32(820), f32(420)
			composer_quotes_clear()
			composer_clear_attachments(&g_app)
			p := Browser_Picker_Payload{
				kind       = "element",
				url        = "http://localhost:3000/settings",
				selector   = "main > button.primary",
				tag        = "button",
				text       = "Save changes",
				html       = `<button class="primary">Save changes</button>`,
				x          = 42,
				y          = 186,
				w          = 140,
				h          = 34,
				image_path = tv.crop,
			}
			quote, who := browser_format_picker_quote(p)
			_ = browser_attach_to_chat(&g_app, nil, quote, who, p.image_path)
			field_clear(&g_app.composer_field)
			_ = field_append_text(&g_app.composer_field, "Make this button full-width on mobile and tighten top padding.", true)

			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			sheet := Rect{16, 16, W - 32, H - 32}
			draw_surface(&dl, sheet, 1, 14.0, &th, 0)

			// Minimal chat message above composer for context
			cx := sheet.x + 64.0
			cw := sheet.w - 128.0
			draw_text(&dl, "The settings form is running on localhost:3000/settings.", cx, sheet.y + 46, sm.body_pt, th.text, .Regular)
			draw_text(&dl, "Mark up the page in the browser to add it here.", cx, sheet.y + 70, sm.body_pt, th.text_secondary, .Regular)

			comp_h := composer_desired_height(&g_app.composer_field, cw, false, len(g_app.composer_attachments))
			comp_r := Rect{cx, sheet.y + sheet.h - comp_h - 20.0, cw, comp_h}
			ime: [4]f32
			att_hit: Composer_Attachment_Hit
			_, _, _, _ = draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Reply...", "Claude Opus 4", .Claude, false,
				true, false, 1.0, &th, .Default, -1, -1, false, &ime,
				g_app.composer_attachments[:], &att_hit,
			)

			path := fmt.tprintf("%s/browser-picker-chip-%s.png", BROWSER_POLISH_PNG_OUT, tv.name)
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
			composer_quotes_clear()
			composer_clear_attachments(&g_app)
		}

		// 3. Browser new-tab detected local dev servers with hover Stop button
		{
			W, H :: f32(880), f32(460)
			g_bsug = {}
			g_bsug.in_flight = true // keep fixture servers stable (no live lsof scan)
			s0 := &g_bsug.running[0]
			s0.url_len = copy(s0.url[:], "http://localhost:3000")
			s0.detail_len = copy(s0.detail[:], "next-server")
			s0.kind = .Running
			s0.port = 3000
			s0.pid = 48120
			s1 := &g_bsug.running[1]
			s1.url_len = copy(s1.url[:], "http://localhost:5173")
			s1.detail_len = copy(s1.detail[:], "vite")
			s1.kind = .Running
			s1.port = 5173
			s1.pid = 48204
			g_bsug.running_n = 2
			g_bsug.recent_len[0] = copy(g_bsug.recent[0][:], "https://docs.diri.dev/browser")
			g_bsug.recent_len[1] = copy(g_bsug.recent[1][:], "https://github.com/cristicretu/diri")
			g_bsug.recent_n = 2
			g_bsug.recent_loaded = true

			bt := &g_app.browsers[0]
			g_app.browser_used[0] = true
			browser_tab_init(bt, "")

			// First pass to compute exact row rects so we can position the hover pointer on row 0's Stop area
			dl0 := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			sheet := Rect{16, 16, W - 32, H - 32}
			_, _ = draw_browser_toolbar(&dl0, sheet, bt, true, &th, .Default, -1, -1, false, 0)
			hmx := bt.sug_rects[0].x + bt.sug_rects[0].w - 28.0
			hmy := bt.sug_rects[0].y + bt.sug_rects[0].h * 0.5

			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			draw_surface(&dl, sheet, 1, 14.0, &th, 0)
			_, _ = draw_browser_toolbar(&dl, sheet, bt, true, &th, .Default, hmx, hmy, false, 0)

			path := fmt.tprintf("%s/browser-devservers-%s.png", BROWSER_POLISH_PNG_OUT, tv.name)
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
	}
}

// Each toolbar button's tooltip over a loaded page. The page is drawn last, as in the app, where it
// is a native view above everything else: a tooltip placed over it would be missing here too.
@(test)
test_browser_tooltips_png :: proc(t: ^testing.T) {
	when BROWSER_POLISH_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory_all(BROWSER_POLISH_PNG_OUT)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	saved_tip, saved_loc := g_tip, g_app.locale
	bt := new(Browser_Tab_State)
	defer {
		g_tip, g_app.locale = saved_tip, saved_loc
		free(bt)
	}
	g_app.locale = .EN
	tip_browser_name_set("Helium")
	browser_tab_init(bt, "http://localhost:3000/settings")
	bt.can_go_back, bt.can_go_forward = true, true
	bt.vp_preset = .Tablet // shows Rotate

	W, H :: f32(760), f32(300)
	pane := Rect{8, 49, W - 16, H - 57}
	g := compute_browser_toolbar_geom(pane, .Default, true)
	buttons := [8]struct{name: string, r: Rect}{
		{"back", g.back_r}, {"forward", g.fwd_r}, {"reload", g.reload_r}, {"servers", g.servers_r},
		{"annotate", g.annot_r}, {"size", g.vp_r}, {"rotate", g.rotate_r}, {"open", g.ext_r},
	}
	for dark in ([2]bool{true, false}) {
		th := theme_build(.Neutral, dark, false)
		bg := th.surfaces[0]
		bg[3] = 1
		for b in buttons {
			mx, my := b.r.x + b.r.w * 0.5, b.r.y + b.r.h * 0.5
			g_tip = {}
			tip_frame_begin(mx, my)
			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			draw_surface(&dl, Rect{8, 8, W - 16, H - 16}, 1, 14.0, &th, 0)
			draw_text(&dl, "Settings", 24, 33, 13, th.text, .Medium)
			geom, _ := draw_browser_toolbar(&dl, pane, bt, true, &th, .Default, mx, my, false, 0)
			tip_page_shown(geom.webview_r)
			_ = tip_frame_end(0, 1.0 / 60, false)
			_ = tip_frame_end(TIP_DELAY + 0.05, 1.0 / 60, false)
			for _ in 0 ..< 40 do _ = tip_frame_end(TIP_DELAY + 0.5, 1.0 / 60, false)
			draw_tip(&dl, W, H, &th)
			bp_draw_mock_page(&dl, geom.webview_r, &th, false)
			path := fmt.ctprintf("%s/tooltip-%s-%s.png", BROWSER_POLISH_PNG_OUT, b.name, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(path, dl.count, W, H, &bg[0]), string(path))
		}
	}
}

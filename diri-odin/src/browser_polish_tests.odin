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
	testing.expect(t, browser_attach_picker_payload(app, nil, p), "payload should attach to composer")
	testing.expect_value(t, g_cq.n, 1)
	testing.expect_value(t, g_cq.q[0].who, "localhost:3000")
	testing.expect(t, strings.contains(g_cq.q[0].text, "Button alignment off by 4px"))
	testing.expect_value(t, len(app.composer_attachments), 1)
	testing.expect_value(t, app.composer_attachments[0], img_path)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)

	// Cancelled payload must not modify composer state.
	testing.expect(t, !browser_attach_picker_payload(app, nil, Browser_Picker_Payload{cancelled = true}))
	testing.expect_value(t, g_cq.n, 1)
}

@(test)
test_browser_float_layout_visibility_and_transitions :: proc(t: ^testing.T) {
	// 1. Layout clamping inside standard and tight chat bounds.
	chat := Rect{250, 44, 900, 620}
	g := browser_float_compute_geom(chat, 420, 320, false)
	testing.expect_value(t, g.card_r.w, f32(420))
	testing.expect_value(t, g.card_r.h, f32(320))
	testing.expect_value(t, g.card_r.x + g.card_r.w, chat.x + chat.w - BROWSER_FLOAT_MARGIN_R)
	testing.expect_value(t, g.card_r.y + g.card_r.h, chat.y + chat.h - BROWSER_FLOAT_MARGIN_B)
	testing.expect(t, g.webview_r.y == g.bar_r.y + g.bar_r.h + 1.0, "webview starts below top bar")
	testing.expect(t, g.webview_r.h > 250.0, "webview fills remaining card height")
	testing.expect(t, g.pick_r.x + g.pick_r.w < g.dock_r.x, "pick does not overlap dock")
	testing.expect(t, g.dock_r.x + g.dock_r.w < g.collapse_r.x, "dock does not overlap collapse")
	testing.expect(t, g.collapse_r.x + g.collapse_r.w < g.close_r.x, "collapse does not overlap close")

	// Collapsed pill has no webview rect.
	gc := browser_float_compute_geom(chat, 420, 320, true)
	testing.expect_value(t, gc.card_r.h, BROWSER_FLOAT_BAR_H)
	testing.expect_value(t, gc.webview_r.w, f32(0))
	testing.expect_value(t, gc.webview_r.h, f32(0))

	// Tight chat bounds clamp card cleanly inside bounds.
	tight := Rect{20, 40, 300, 230}
	gt := browser_float_compute_geom(tight, 600, 500, false)
	testing.expect(t, gt.card_r.x >= tight.x, "tight float stays inside left edge")
	testing.expect(t, gt.card_r.y >= tight.y, "tight float stays inside top edge")
	testing.expect(t, gt.card_r.x + gt.card_r.w <= tight.x + tight.w, "tight float stays inside right edge")
	testing.expect(t, gt.card_r.y + gt.card_r.h <= tight.y + tight.h, "tight float stays inside bottom edge")

	// 2. Visibility gating behind overlays, wrong chat, home, split, canvas, collapsed.
	fl := Browser_Float_State{active = true, width = 420, height = 320}
	browser_float_set_ids(&fl, "browser-1", "chat-1")

	sc, sw := browser_float_should_show(&fl, "chat-1", true, -1, false, false, false, false)
	testing.expect(t, sc && sw, "visible on hosting chat with no overlays")

	// Behind modal / ⌘K palette / dropdown (browser_obscured == true): chrome stays, live WKWebView hides!
	sc, sw = browser_float_should_show(&fl, "chat-1", true, -1, false, false, false, true)
	testing.expect(t, sc && !sw, "WKWebView hidden when obscured by modal/palette")

	// Collapsed: chrome pill visible, WKWebView hidden.
	fl.collapsed = true
	sc, sw = browser_float_should_show(&fl, "chat-1", true, -1, false, false, false, false)
	testing.expect(t, sc && !sw, "WKWebView hidden when collapsed")
	fl.collapsed = false

	// Switched to another chat: completely hidden.
	sc, sw = browser_float_should_show(&fl, "chat-2", true, -1, false, false, false, false)
	testing.expect(t, !sc && !sw, "hidden on other chats")

	// Home, split view, schedules, canvas, non-chat: completely hidden.
	sc, sw = browser_float_should_show(&fl, "chat-1", true, -1, true, false, false, false)
	testing.expect(t, !sc && !sw, "hidden on Home")
	sc, sw = browser_float_should_show(&fl, "chat-1", true, 0, false, false, false, false)
	testing.expect(t, !sc && !sw, "hidden when in split view")
	sc, sw = browser_float_should_show(&fl, "chat-1", true, -1, false, true, false, false)
	testing.expect(t, !sc && !sw, "hidden on Schedules")
	sc, sw = browser_float_should_show(&fl, "chat-1", true, -1, false, false, true, false)
	testing.expect(t, !sc && !sw, "hidden on Canvas")
	sc, sw = browser_float_should_show(&fl, "chat-1", false, -1, false, false, false, false)
	testing.expect(t, !sc && !sw, "hidden on non-chat session")

	// 3. Dock <-> Float state transitions on an App_State.
	saved_fl := g_browser_float
	defer g_browser_float = saved_fl
	g_browser_float = {}

	app := new(App_State)
	defer free(app)
	app.agent_count = 2
	app.agents[0] = Agent_Thread{kind = .Chat, group = 0, term_slot = -1, browser_slot = -1, note_slot = -1}
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "chat-host")
	app.agents[1] = Agent_Thread{kind = .Browser, group = 0, term_slot = -1, browser_slot = 0, note_slot = -1}
	app.agents[1].id_len = copy(app.agents[1].id_buf[:], "browser-1")
	app.browser_used[0] = true
	browser_tab_init(&app.browsers[0], "http://localhost:3000")
	app.active_agent = 1
	app.prev_active_agent = 0

	// Toggle float from standalone browser tab -> selects host chat & activates float.
	testing.expect(t, browser_float_toggle_from_tab(app, 1))
	testing.expect(t, g_browser_float.active)
	testing.expect_value(t, browser_float_browser_id(&g_browser_float), "browser-1")
	testing.expect_value(t, browser_float_host_id(&g_browser_float), "chat-host")
	testing.expect_value(t, app.active_agent, 0)

	// Collapse -> Expand.
	browser_float_toggle_collapse(&g_browser_float)
	testing.expect(t, g_browser_float.collapsed)
	browser_float_toggle_collapse(&g_browser_float)
	testing.expect(t, !g_browser_float.collapsed)

	// Dock -> disables float and creates a 2-pane split with host chat + browser.
	testing.expect(t, browser_float_dock(app))
	testing.expect(t, !g_browser_float.active)
	si, _ := find_split_for_agent(app, 1)
	testing.expect(t, si >= 0, "docked browser joins split beside hosting chat")
	testing.expect_value(t, app.splits[si].pane_count, 2)

	// Float again from inside the split -> removes browser from split and floats over host chat.
	testing.expect(t, browser_float_toggle_from_tab(app, 1))
	testing.expect(t, g_browser_float.active)
	si2, _ := find_split_for_agent(app, 1)
	testing.expect(t, si2 < 0, "floated browser leaves split pane")

	// Close -> clears active float state.
	browser_float_close(&g_browser_float)
	testing.expect(t, !g_browser_float.active)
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

	testing.expect(t, g.url_r.x + g.url_r.w < g.pick_r.x, "url pill left of pick")
	testing.expect(t, g.pick_r.x + g.pick_r.w < g.region_r.x, "pick left of region")
	testing.expect(t, g.region_r.x + g.region_r.w < g.vp_r.x, "region left of viewport")
	testing.expect(t, g.vp_r.x + g.vp_r.w < g.rotate_r.x, "viewport left of rotate")
	testing.expect(t, g.rotate_r.x + g.rotate_r.w < g.float_r.x, "rotate left of float")
	testing.expect(t, g.float_r.x + g.float_r.w < g.ext_r.x, "float left of external")

	bt: Browser_Tab_State
	browser_tab_init(&bt, "http://localhost:3000")
	bt.vp_preset = .Mobile
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.pick_r.x + 10, g.pick_r.y + 10), Browser_Toolbar_Action.Pick_Element)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.region_r.x + 10, g.region_r.y + 10), Browser_Toolbar_Action.Annotate_Region)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.vp_r.x + 10, g.vp_r.y + 10), Browser_Toolbar_Action.Open_Viewport_Menu)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.rotate_r.x + 10, g.rotate_r.y + 10), Browser_Toolbar_Action.Rotate_Viewport)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt, g.float_r.x + 10, g.float_r.y + 10), Browser_Toolbar_Action.Float_Preview)

	// On empty new-tab page, Pick and Region do nothing.
	bt_empty: Browser_Tab_State
	browser_tab_init(&bt_empty, "")
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt_empty, g.pick_r.x + 10, g.pick_r.y + 10), Browser_Toolbar_Action.None)
	testing.expect_value(t, browser_toolbar_hit_test(g, &bt_empty, g.region_r.x + 10, g.region_r.y + 10), Browser_Toolbar_Action.None)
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
	saved_fl := g_browser_float
	saved_vp := g_browser_vp_menu
	saved_bsug := g_bsug
	defer {
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
		g_app = saved_app^
		free(saved_app)
		g_browser_float = saved_fl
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
			_ = browser_attach_picker_payload(&g_app, nil, p)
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
			draw_text(&dl, "Pick any element or drag a region in the browser to attach it here.", cx, sheet.y + 70, sm.body_pt, th.text_secondary, .Regular)

			comp_h := composer_desired_height(&g_app.composer_field, cw, false, len(g_app.composer_attachments))
			comp_r := Rect{cx, sheet.y + sheet.h - comp_h - 20.0, cw, comp_h}
			ime: [4]f32
			att_hit: Composer_Attachment_Hit
			_, _, _, _ = draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Reply...", "Claude Opus 4", 0, false,
				true, false, 1.0, &th, .Default, -1, -1, false, &ime,
				g_app.composer_attachments[:], &att_hit,
			)

			path := fmt.tprintf("%s/browser-picker-chip-%s.png", BROWSER_POLISH_PNG_OUT, tv.name)
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
			composer_quotes_clear()
			composer_clear_attachments(&g_app)
		}

		// 3. Floating preview over chat (expanded + collapsed)
		for collapsed in ([2]bool{false, true}) {
			W, H :: f32(1040), f32(620)
			g_app.agent_count = 2
			g_app.agents[0] = Agent_Thread{kind = .Chat, group = 0, term_slot = -1, browser_slot = -1, note_slot = -1}
			g_app.agents[0].id_len = copy(g_app.agents[0].id_buf[:], "chat-demo")
			g_app.agents[1] = Agent_Thread{kind = .Browser, group = 0, term_slot = -1, browser_slot = 0, note_slot = -1}
			g_app.agents[1].id_len = copy(g_app.agents[1].id_buf[:], "browser-demo")
			g_app.browser_used[0] = true
			browser_tab_init(&g_app.browsers[0], "http://localhost:3000/settings")
			g_app.browsers[0].title_len = copy(g_app.browsers[0].title_buf[:], "localhost:3000/settings")
			g_app.browsers[0].native_slot = -1 // draw mock content cleanly inside card

			g_browser_float = Browser_Float_State{
				active    = true,
				collapsed = collapsed,
				width     = 420,
				height    = 320,
			}
			browser_float_set_ids(&g_browser_float, "browser-demo", "chat-demo")

			dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
			draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)
			sheet := Rect{16, 16, W - 32, H - 32}
			draw_surface(&dl, sheet, 1, 14.0, &th, 0)

			// Chat conversation + composer behind the floating preview
			col_x := sheet.x + 88.0
			col_w := min(680.0, sheet.w - 176.0)
			ub := Rect{col_x + col_w - 340, sheet.y + 36, 340, 42}
			draw_surface(&dl, ub, 2, 16.0, &th, 0)
			draw_text_centered_y(&dl, "Update the settings form and preview it.", ub.x + 14, ub, sm.body_pt, th.text, .Regular)

			draw_text(&dl, "Updated the notification row spacing and primary button alignment.", col_x, sheet.y + 114, sm.body_pt, th.text, .Regular)
			draw_text(&dl, "Opened a floating preview of localhost:3000/settings so you can inspect it", col_x, sheet.y + 138, sm.body_pt, th.text_secondary, .Regular)
			draw_text(&dl, "without leaving the thread.", col_x, sheet.y + 160, sm.body_pt, th.text_secondary, .Regular)

			field_clear(&g_app.composer_field)
			comp_h := composer_desired_height(&g_app.composer_field, col_w, false, 0)
			comp_r := Rect{col_x, sheet.y + sheet.h - comp_h - 18.0, col_w, comp_h}
			ime: [4]f32
			_, _, _, _ = draw_ff_input_message(&dl, comp_r, &g_app.composer_field, "Reply...", "Claude Opus 4", 0, false, false, false, 1.0, &th, .Default, -1, -1, false, &ime)

			chat_bounds := Rect{sheet.x, sheet.y + 20.0, sheet.w, comp_r.y - (sheet.y + 20.0) - 8.0}
			vis_slots := [4]i32{-1, -1, -1, -1}
			vis_n := 0
			// Hover top-left resize handle when expanded to show the subtle corner grip
			g_preview := browser_float_compute_geom(chat_bounds, 420, 320, collapsed)
			hmx := collapsed ? f32(-1) : (g_preview.resize_r.x + 6.0)
			hmy := collapsed ? f32(-1) : (g_preview.resize_r.y + 6.0)
			browser_float_draw(&dl, &g_app, chat_bounds, "chat-demo", true, -1, false, false, false, false, false, &th, sm, hmx, hmy, &vis_slots, &vis_n)
			if !collapsed {
				bp_draw_mock_page(&dl, g_browser_float.geom.webview_r, &th, true, 10.0)
			}

			suffix := collapsed ? "collapsed" : "expanded"
			path := fmt.tprintf("%s/browser-float-%s-%s.png", BROWSER_POLISH_PNG_OUT, suffix, tv.name)
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}

		// 4. Browser new-tab detected local dev servers with hover Stop button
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

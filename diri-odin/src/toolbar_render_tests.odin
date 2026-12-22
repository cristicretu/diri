package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Opt-in: DIRI_TOOLBAR_PNG=<dir> renders the toolbar through app_frame for every chrome, sidebar
// side and split, one PNG each (<chrome>-<side>-<layout>.png). Uses a scratch HOME under
// build/test-homes, removed afterwards. Nothing renders without the variable.

@(private = "file") TR_W :: f32(1240)
@(private = "file") TR_H :: f32(520)

@(private = "file")
g_tr: struct {
	quads:        [^]Quad,
	qcap, qc:     i32,
	bg:           [4]f32,
}

// A session at work, on a branch with changes and a PR, so every part of the row shows.
@(private = "file")
tr_fixture :: proc() {
	wi := &g_app.ws_inspect
	wi.is_git_repo = true
	b := "toolbar-status"
	copy(wi.branch_buf[:], b)
	wi.branch_len = len(b)
	wi.additions, wi.deletions = 42, 8
	wi.has_pr, wi.pr_number = true, 1162
	if ai := find_agent_idx_by_id(&g_app, "t-a"); ai >= 0 do g_app.agents[ai].turn = .Working
}

@(private = "file")
tr_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	tr_fixture()
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), TR_W, TR_H, 1.0 / 60, g_tr.quads, g_tr.qcap, &g_tr.qc, &g_tr.bg, &dark, &ime)
	if g_chrome.kind == .Mac { // headless renders have no system buttons: draw where AppKit puts them
		dl := Draw_List{quads = g_tr.quads, count = g_tr.qc, cap = g_tr.qcap}
		cy := toolbar_row_center_y()
		cols := [3]u32{0xFF5F57, 0xFEBC2E, 0x28C840}
		for i in 0 ..< 3 do draw_rect(&dl, Rect{traffic_lights_left() + f32(i) * 20 + 1, cy - 6, 12, 12}, rgba_hex(cols[i]), 6)
		g_tr.qc = dl.count
	}
}

@(private = "file")
tr_thread :: proc(b: ^strings.Builder, id, title, cwd: string, first: bool) {
	if !first do strings.write_byte(b, ',')
	fmt.sbprintf(b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, title, cwd, diri_now_unix())
	for k in 0 ..< 5 {
		if k > 0 do strings.write_byte(b, ',')
		fmt.sbprintf(b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"Run the toolbar checks again (%d)?","steps":[]}},`, k + 1)
		strings.write_string(b, `{"from_user":false,"model_id":"claude-opus-5-5","text":"- **Single pane:** the title, what the agent is doing, and the branch share one row\n- **Split:** each pane names its session; the focused one carries the branch\n- **Scrolled:** the conversation fades out under the header instead of a rule","steps":[]}`)
	}
	strings.write_string(b, "]}")
}

@(private = "file")
tr_png :: proc(t: ^testing.T, out, name: string) {
	p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", out, name), context.temp_allocator)
	bg := g_tr.bg
	bg[3] = 1
	testing.expect(t, diri_os_headless_render_png(p, g_tr.qc, TR_W, TR_H, &bg[0]))
}

@(test)
test_toolbar_render :: proc(t: ^testing.T) {
	out, ok := os.lookup_env("DIRI_TOOLBAR_PNG", context.allocator)
	if !ok do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/toolbar-render-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	saved_chrome := g_chrome
	defer {
		g_chrome = saved_chrome
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
	}
	repo := "/tmp/diri-toolbar-fixture"

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-a"}},"groups":[{{"name":"acme/web","path":"%s"}}],"threads":[`, repo)
	tr_thread(&b, "t-a", "Fix checkout total wrapping", repo, true)
	tr_thread(&b, "t-b", "Toolbar redesign", repo, false)
	strings.write_string(&b, "]}")
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return
	g_tr.quads = diri_os_headless_quad_buf(&g_tr.qcap)

	CHROMES := [3]Chrome_Style{.Mac, .Windows, .Linux}
	CNAMES := [3]string{"mac", "win", "linux"}
	SIDES := [3]string{"left", "right", "hidden"}
	for c, ci in CHROMES {
		g_chrome = chrome_default(c)
		for side, si in SIDES {
			want_side := si == 1 ? Sidebar_Side.Right : Sidebar_Side.Left
			if g_app.sidebar_side != want_side do toggle_sidebar_side(&g_app)
			if g_app.sidebar_open != (si != 2) do toggle_sidebar_open(&g_app)
			for split in 0 ..< 2 {
				g_app.splits = {}
				if split == 1 {
					layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"splits":[{"focused":0,"panes":[{"k":"chat","id":"t-a"},{"k":"chat","id":"t-b"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
				}
				select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
				for _ in 0 ..< 40 do tr_frame()
				tr_png(t, out, fmt.tprintf("%s-%s-%s", CNAMES[ci], side, split == 1 ? "split" : "single"))
				free_all(context.temp_allocator)
			}
		}
	}

	// macOS, sidebar left: scrolled a little, then the split menu open.
	g_chrome = chrome_default(.Mac)
	if g_app.sidebar_side != .Left do toggle_sidebar_side(&g_app)
	if !g_app.sidebar_open do toggle_sidebar_open(&g_app)
	g_app.splits = {}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	for _ in 0 ..< 20 do tr_frame()
	tr_png(t, out, "mac-left-top")
	scroll := [1]Event{{kind = .Scroll, x = 760, y = 320, dy = 74}}
	tr_frame(scroll[:])
	for _ in 0 ..< 40 do tr_frame()
	tr_png(t, out, "mac-left-scrolled")
	free_all(context.temp_allocator)

	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"splits":[{"focused":0,"panes":[{"k":"chat","id":"t-a"},{"k":"chat","id":"t-b"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	for _ in 0 ..< 20 do tr_frame()
	tr_png(t, out, "mac-left-split")
	free_all(context.temp_allocator)

	// One chat scrolled, the other at its top: the sheet's edge runs unbroken across both.
	for x, i in ([2]f32{560, 1000}) {
		up := [1]Event{{kind = .Scroll, x = x, y = 320, dy = i == 0 ? 74 : 4000}}
		tr_frame(up[:])
	}
	for dark in ([2]bool{false, true}) {
		g_app.dark_mode = dark
		for _ in 0 ..< 40 do tr_frame()
		tr_png(t, out, dark ? "mac-split-scrolled-dark" : "mac-split-scrolled-light")
	}
	free_all(context.temp_allocator)

	// The Computer pane beside the chat, showing the picture just drawn (cua_computer_view.odin).
	g_app.splits = {}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	cua_live_store_clear(&g_cua_live)
	defer cua_live_store_clear(&g_cua_live)
	defer cua_computer_close()
	for i in 1 ..= 7 {
		cua_live_store_push(&g_cua_live, Cua_Live_Frame{
			thread_id = strings.clone("t-a"), surface = strings.clone("tab:1"),
			title = strings.clone("Acme checkout"), url = strings.clone(i < 7 ? "https://acme.dev/checkout" : ""),
			action = strings.clone("Pressed Escape · Clicked Save"),
			image_path = fmt.aprintf("%s/mac-left-split.png", out), step = i, ts_ms = i64(i),
		})
	}
	for _ in 0 ..< 20 do tr_frame()
	tr_png(t, out, "computer-closed")
	cua_computer_toggle("t-a")
	for side in ([2]Sidebar_Side{.Left, .Right}) {
		if g_app.sidebar_side != side do toggle_sidebar_side(&g_app)
		for dark in ([2]bool{true, false}) {
			g_app.dark_mode = dark
			g_cua_comp.scrub_idx = dark ? -1 : 3
			g_cua_comp.mode = dark ? .Pin : .Interact
			for _ in 0 ..< 40 do tr_frame()
			tr_png(t, out, fmt.tprintf("computer-%s-%s", side == .Left ? "left" : "right", dark ? "dark" : "light"))
			free_all(context.temp_allocator)
		}
	}

	// Every other kind of tab, alone and right of a scrolled chat: the sheet's edge is whole round each.
	cua_computer_close()
	if g_app.sidebar_side != .Left do toggle_sidebar_side(&g_app)
	tr_tabs(t, out, home)
}

@(private = "file")
tr_tabs :: proc(t: ^testing.T, out, home: string) {
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", home)
	defer {delete(g_test_data_dir); g_test_data_dir = prev_data_dir}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))

	ids: [5]string
	names := [5]string{"terminal", "note", "browser", "phone", "changes"}
	take :: proc(idx: int) -> string {return idx >= 0 ? strings.clone(agent_id(&g_app.agents[idx])) : ""}
	defer for id in ids do delete(id)

	ti := alloc_agent_at_front(&g_app)
	g_app.agents[ti] = Agent_Thread{data = Terminal_Data{slot = 0, agent = .Shell}, group = 0, sort_ts = diri_now_unix()}
	a := &g_app.agents[ti]
	a.id_len = copy(a.id_buf[:], "tr-term")
	a.title_len = copy(a.title_buf[:], "Shell")
	g_app.terms[0] = term_session_create(100, 30, true)
	defer {term_session_destroy(g_app.terms[0]); g_app.terms[0] = nil}
	files := [8]string{"cart/total.test.ts", "cart/discounts.test.ts", "checkout/address.test.ts", "checkout/payment.test.ts", "checkout/summary.test.ts", "orders/history.test.ts", "orders/refund.test.ts", "ui/button.test.ts"}
	term_feed(g_app.terms[0], transmute([]u8)string("~/acme/web > pnpm test\r\n\r\n"))
	for f, i in files do term_feed(g_app.terms[0], transmute([]u8)fmt.tprintf(" \x1b[32m✓\x1b[0m src/%s \x1b[90m(%d tests) %dms\x1b[0m\r\n", f, 4 + i * 3 % 7, 12 + i * 17 % 40))
	term_feed(g_app.terms[0], transmute([]u8)string("\r\n\x1b[30;42m PASS \x1b[0m 8 files, 53 tests\r\n\r\n~/acme/web > "))
	ids[0] = strings.clone("tr-term")

	ids[1] = take(create_note_session(&g_app, 0, title_fallback = "Checkout notes", show = false))
	if ed := app_note_for_agent(&g_app, find_agent_idx_by_id(&g_app, ids[1])); ed != nil {
		note_doc_from_markdown(&ed.doc, "The total wraps under the button on small phones.\n\n- [x] Keep the total on one line\n- [ ] Shorten long product names\n\n## Next\n\n- Ask support how often refunds come up\n- Try the summary above the address\n")
	}
	ids[2] = take(create_browser_session(&g_app, 0, "", show = false))

	pi := alloc_agent_at_front(&g_app)
	phone_pane_init(&g_app.phones[0], 0)
	g_app.phone_used[0] = true
	defer {phone_pane_destroy(&g_app.phones[0]); g_app.phone_used[0] = false}
	g_app.agents[pi] = Agent_Thread{data = Phone_Data{slot = 0}, group = 0, sort_ts = diri_now_unix()}
	a = &g_app.agents[pi]
	a.id_len = copy(a.id_buf[:], "phone-1")
	a.title_len = copy(a.title_buf[:], "iPhone")
	ids[3] = strings.clone("phone-1")

	// A new file longer than the pane, so its green lines run into every edge.
	repo := fmt.tprintf("%s/demo", home)
	_ = os.make_directory_all(repo)
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	src := strings.builder_make(context.temp_allocator)
	for w in ([10]string{"subtotal", "discount", "shipping", "tax", "tip", "credit", "refund", "deposit", "fee", "rounding"}) {
		fmt.sbprintf(&src, "export function %s(cart: Cart): Money {{\n  const lines = cart.lines.filter((l) => l.kind === \"%s\");\n  return sum(lines.map((l) => l.amount));\n}}\n\n", w, w)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/total.ts", repo), src.buf[:])
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	diff_view_open(&g_app, repo, false)
	defer {
		clear(&g_dv.collapsed)
		g_dv.cwd_len, g_dv.tid_len, g_dv.res = 0, 0, nil
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
	}
	{
		h := runtime.heap_allocator()
		r := new(Diff_Result, h)
		p, lbl, err := diff_load(repo, "t-a", .Uncommitted, h)
		r^ = {cwd = strings.clone(repo, h), tid = strings.clone("", h), scope = .Uncommitted, patch = p, label = strings.clone(lbl, h), err = strings.clone(err, h)}
		diff_cache_install(r)
	}
	g_dv.dirty = true
	ids[4] = strings.clone(DIFF_AGENT_ID)

	away := [1]Event{{kind = .Mouse_Move, x = 120, y = 460}}
	tr_frame(away[:])
	for id, i in ids {
		for split in ([2]bool{false, true}) {
			g_app.splits = {}
			idx := find_agent_idx_by_id(&g_app, id)
			if !testing.expectf(t, idx >= 0, "%s row", names[i]) do continue
			if split {
				chat := find_agent_idx_by_id(&g_app, "t-a")
				testing.expect(t, split_put(&g_app, idx, chat, .Right))
				idx = chat
			}
			select_agent(&g_app, idx)
			for _ in 0 ..< 40 do tr_frame()
			for dark in ([2]bool{true, false}) {
				g_app.dark_mode = dark
				for _ in 0 ..< 20 do tr_frame()
				tr_png(t, out, fmt.tprintf("tab-%s-%s-%s", names[i], split ? "split" : "single", dark ? "dark" : "light"))
			}
		}
	}
	g_app.splits = {}
	g_app.dark_mode = true
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	for _ in 0 ..< 40 do tr_frame()
	tr_png(t, out, "tab-chat-single-dark")
	sched_page_open(&g_app, .List, "")
	for _ in 0 ..< 40 do tr_frame()
	tr_png(t, out, "tab-schedules-single-dark")
	sched_page_leave(&g_app)
	start_new_chat_home(&g_app, 0)
	for _ in 0 ..< 60 do tr_frame()
	tr_png(t, out, "tab-home-single-dark")
}

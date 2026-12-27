package diri

// What the caches are keyed on, and that they stay small (chat_height_cache.odin, text_fit_cache.odin,
// path_keys.odin, remote.odin, agent_events.odin, state_tail.odin, platform_macos.m).
// DIRI_CACHE_PNG=<folder> also writes the frames of the chat tests.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import rp "../rproto"

// ── Images that arrive while their message is off screen ─────────────────────

@(private = "file")
CB_W :: f32(1100)
@(private = "file")
CB_H :: f32(720)

// app_frame frees the temp allocator: nothing kept across a frame may live there.
@(private = "file")
cb_frame :: proc(ev: []Event = nil) -> (quads: i32, bg: [4]f32) {
	qcap: i32
	buf := diri_os_headless_quad_buf(&qcap)
	ime: [4]f32
	dark: bool
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(ev), i32(len(ev)), CB_W, CB_H, 1.0 / 60, buf, qcap, &quads, &bg, &dark, &ime)
	return
}

@(private = "file")
cb_frame_shot :: proc(parts: ..any) {
	name_buf: [256]u8
	n := 0
	for p in parts do n += len(fmt.bprint(name_buf[n:], p))
	quads, bg := cb_frame()
	dir, want := os.lookup_env("DIRI_CACHE_PNG", context.temp_allocator)
	if want do _ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", dir, string(name_buf[:n])), context.temp_allocator), quads, CB_W, CB_H, raw_data(bg[:]))
}

// A chat with one image near its start, opened with the image still loading.
@(private = "file")
cb_open_chat :: proc(t: ^testing.T, home, img: string, split: bool) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":false,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"site","path":"%s/site"}}],"threads":[`, home)
	for id, ti in ([2]string{"c-img", "c-other"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, ti == 0 ? "Sidebar spacing" : "Release notes", home, diri_now_unix() - i64(ti) * 60)
		for mi in 0 ..< (ti == 0 ? 14 : 2) {
			if mi > 0 do strings.write_byte(&b, ',')
			text := mi % 2 == 0 ? fmt.tprintf("Step %d: what is left to check?", mi / 2 + 1) : fmt.tprintf("Step %d is done. The rows now share one spacing value, so the list and the panel line up at every width. I checked the compact size too, and the two columns still end on the same pixel.\\n\\n- The header keeps its height\\n- The footer moved by two pixels", mi / 2 + 1)
			if ti == 0 && mi == 1 do text = fmt.tprintf("Here is how it looks now.\\n\\n![The sidebar after the change](%s)\\n\\nThe rows are closer together.", img)
			fmt.sbprintf(&b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":"%s","steps":[]}}`, mi % 2 == 0, text)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return false
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return false
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	if split do layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":false,"splits":[{"focused":0,"panes":[{"k":"chat","id":"c-img"},{"k":"chat","id":"c-other"}],"tree":{"d":"row","r":0.6,"a":{"p":0},"b":{"p":1}}}]}`))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "c-img"))
	for _ in 0 ..< 20 do _, _ = cb_frame()
	return true
}

@(private = "file")
cb_image_chat :: proc(t: ^testing.T, split: bool) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	// Before HOME changes: Metal saves its pipelines there in the background, after this returns.
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/cache-img-%v-%d", #directory, split, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	src, rerr := os.read_entire_file(fmt.tprintf("%s/../../docs/images/diri-agent-lineup.png", #directory), context.temp_allocator)
	if rerr != nil do return
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_headless_images_hold(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		chat_height_cache_destroy(&g_app.chat_h_cache)
		g_app.chat_h_cache = {}
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	where_ := split ? "split" : "chat"
	src = slice.clone(src)
	defer delete(src)

	for reading in ([]bool{false, true}) {
		// Loading again for the second round: the same bytes under another name.
		round := reading ? "-reading-" : "-end-"
		path := fmt.aprintf("%s/lineup%s.png", home, round) // a path no other test has loaded
		defer delete(path)
		if os.write_entire_file(path, src) != nil do return
		diri_os_headless_images_hold(true)
		if !cb_open_chat(t, home, path, split) do return
		c := split ? &g_split_h_cache[0] : &g_app.chat_h_cache
		sc := split ? &g_app.split_vis.pane_scrolls[0] : &g_app.chat_scroll
		vp_h := split ? g_app.split_vis.pane_vp_rects[0].h : g_app.last_chat_vp_h
		at_end :: proc(sc: ^Scroll_Area, vp_h: f32) -> bool {return abs(sc.offset - max(0, sc.content_h - vp_h)) < 0.6}
		if !testing.expect(t, at_end(sc, vp_h) && len(c.entries) == 14, "opens at its end") do return
		if reading { // a little above the end: no longer following it
			if split {
				sc.offset -= 60
				chat_follow_pane_moved(&g_app, 0, 0, 10)
			} else {
				ev := [1]Event{{kind = .Scroll, x = CB_W * 0.6, y = 300, dy = 60}}
				_, _ = cb_frame(ev[:])
			}
			_, _ = cb_frame()
			_, _ = cb_frame()
			testing.expect(t, !at_end(sc, vp_h), "scrolled up")
		}
		testing.expect(t, sc.offset > c.entries[0].total_h + c.entries[1].total_h + CHAT_CULL_MARGIN, "the image is far above the view")
		h0, content0 := c.entries[1].total_h, sc.content_h
		// How far the newest message is from the top of the view.
		from_top :: proc(c: ^Chat_Height_Cache, sc: ^Scroll_Area) -> f32 {
			y: f32
			for e in c.entries[:13] do y += e.total_h
			return y - sc.offset
		}
		y0 := from_top(c, sc)
		testing.expect(t, c.entries[1].waiting, "its message waits for it")
		cb_frame_shot(where_, round, "loading")

		diri_os_headless_images_hold(false) // it arrives
		cb_frame_shot(where_, round, "arrived")
		grew := c.entries[1].total_h - h0
		testing.expectf(t, grew > 100 && !c.entries[1].waiting, "%s: measured again with the image (grew %.0f)", where_, grew)
		testing.expectf(t, abs(sc.content_h - content0 - grew) < 0.6, "%s: the chat is longer by as much (%.0f, was %.0f)", where_, sc.content_h, content0)
		testing.expectf(t, abs(from_top(c, sc) - y0) < 0.6, "%s: what is on screen stays put (%.1f, was %.1f)", where_, from_top(c, sc), y0)
		testing.expect(t, at_end(sc, vp_h) == !reading, "still at the end, or still above it")
		for _ in 0 ..< 3 do _, _ = cb_frame()
		testing.expectf(t, abs(from_top(c, sc) - y0) < 0.6, "%s: and on the frames after (%.1f, was %.1f)", where_, from_top(c, sc), y0)

		// Up to the image: every frame moves by what was scrolled, no more.
		worst: f32
		for i in 0 ..< 60 {
			if sc.offset <= 60 do break
			before := from_top(c, sc)
			want := min(sc.offset, 40)
			if split {
				sc.offset -= want
				g_app.agents[g_app.splits[0].panes[0]].saved_follow = false
			} else {
				g_app.chat_follow.mode = Chat_Read{}
				sc.offset -= want
			}
			cb_frame_shot(where_, round, "up-", i / 10, i % 10)
			worst = max(worst, abs(from_top(c, sc) - before - want))
		}
		testing.expectf(t, worst < 0.6, "%s: no jump on the way up (%.1f)", where_, worst)
	}
}

@(test)
test_image_arriving_off_screen_updates_the_chat :: proc(t: ^testing.T) {cb_image_chat(t, false)}

@(test)
test_image_arriving_off_screen_updates_a_split :: proc(t: ^testing.T) {cb_image_chat(t, true)}

@(test)
test_chat_height_key_covers_width_and_language :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // reads the app's language and size
	defer sync.mutex_unlock(&g_dterm_test_mu)
	user, reply := Store_Message{from_user = true, text = "hello world"}, Store_Message{text = "hello world"}
	key :: proc(m: ^Store_Message, col_w, inset: f32) -> u64 {return chat_msg_height_key(m, col_w, 14, false, false, inset)}
	// The column grew by as much as the reply's indent: a reply still wraps at 640, a sent message doesn't.
	testing.expect_value(t, key(&reply, 666, 26), key(&reply, 640, 0))
	testing.expect(t, key(&user, 666, 26) != key(&user, 640, 0), "a sent message wraps to the column")
	testing.expect_value(t, key(&user, 640, 26), key(&user, 640, 0))

	loc, tier := g_app.locale, g_app.size_tier
	defer g_app.locale, g_app.size_tier = loc, tier
	g_app.locale, g_app.size_tier = .EN, .Default
	k := key(&reply, 640, 0)
	g_app.locale = .ES
	testing.expect(t, key(&reply, 640, 0) != k, "language")
	g_app.locale, g_app.size_tier = .EN, .Compact
	testing.expect(t, key(&reply, 640, 0) != k, "interface size")

	// Waiting for an image: good until one arrives, whichever it is.
	c: Chat_Height_Cache
	defer chat_height_cache_destroy(&c)
	chat_height_cache_bind(&c, "t", 2)
	chat_height_cache_put(&c, 0, {key = 7, total_h = 100, rec_h = 100, waiting = true})
	chat_height_cache_put(&c, 1, {key = 7, total_h = 100, rec_h = 100})
	_, ok := chat_height_cache_get(&c, 0, 7)
	testing.expect(t, ok, "nothing arrived yet")
	c.entries[0].img_gen -= 1
	c.entries[1].img_gen -= 1
	_, ok = chat_height_cache_get(&c, 0, 7)
	testing.expect(t, !ok && c.entries[0].waiting, "an image arrived since")
	_, ok = chat_height_cache_get(&c, 1, 7)
	testing.expect(t, ok, "a message with no image missing doesn't care")
}

// ── Fonts ────────────────────────────────────────────────────────────────────

@(test)
test_font_change_measures_text_again :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // fonts are app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	code, term := strings.clone(code_font_family(), context.temp_allocator), strings.clone(term_font_family(), context.temp_allocator)
	defer {code_font_set_family(code); term_font_set_family(term)}
	path := "src/components/settings/appearance/AppearancePanel.tsx"
	for st in ([]Font_Style{.Mono, .Terminal}) {
		set := st == .Mono ? code_font_set_family : term_font_set_family
		set("")
		other := st == .Mono ? Font_Style.Terminal : .Mono
		key, untouched := text_fit_key(path, 12, 300, st), text_fit_key(path, 12, 300, other)
		text_fit_store(key, 40)
		_, ok := text_fit_lookup(key)
		testing.expect(t, ok, "kept")
		set("Menlo")
		_, ok = text_fit_lookup(text_fit_key(path, 12, 300, st))
		testing.expectf(t, !ok, "%v: not the other font's cut", st)
		testing.expect_value(t, text_fit_key(path, 12, 300, other), untouched)
	}
	testing.expect_value(t, font_style_gen(.Math_Roman), 0)
	testing.expect_value(t, font_style_gen(.Regular), g_ui_font_gen)
	ui_key := text_fit_key(path, 12, 300, .Regular)
	text_fit_store(ui_key, 33)
	_, ok_ui := text_fit_lookup(ui_key)
	testing.expect(t, ok_ui, "regular fit cached")
	ui_font_gen_bump()
	_, ok_ui = text_fit_lookup(text_fit_key(path, 12, 300, .Regular))
	testing.expect(t, !ok_ui, "skin UI font change invalidates regular fit cache")
	when ODIN_OS == .Darwin {
		// Words with letters outside ASCII go through the width cache that is saved to disk.
		w := "naïve_größe_übersicht"
		code_font_set_family("")
		a := measure_text(w, 12, .Mono)
		code_font_set_family("Menlo")
		b := measure_text(w, 12, .Mono)
		testing.expectf(t, abs(a - b) > 1, "the new font's width (%.1f, was %.1f)", b, a)
		code_font_set_family("")
		testing.expect_value(t, measure_text(w, 12, .Mono), a)
	}
}

when ODIN_OS == .Darwin {
	// An empty glyph atlas for the next test: a full one starts over in the middle of its picture.
	@(private = "file")
	cb_atlas_empty :: proc() {
		_ = diri_os_headless_init(1.0, 1.0)
		_ = diri_os_headless_init(2.0, 1.0)
	}

	@(test)
	test_font_cache_lets_fonts_go :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !diri_os_headless_init(2.0, 1.0) do return
		defer cb_atlas_empty()
		g: [64]Shaped_Glyph
		draw :: proc(g: []Shaped_Glyph, pt: f32) -> (w: f32) {
			s := "Aé"
			_ = diri_os_shape_text(raw_data(s), i32(len(s)), pt, 0, 0, raw_data(g), i32(len(g)), &w)
			return
		}
		first := draw(g[:], 13)
		uv := g[0]
		for i in 0 ..< 400 do _ = draw(g[:], 20 + f32(i) * 0.25)
		testing.expectf(t, diri_os_fonts_held() <= 128, "%d fonts held", diri_os_fonts_held())
		// The first font left and came back: same width, and its glyph has the same shape.
		testing.expect_value(t, draw(g[:], 13), first)
		testing.expect(t, g[0].w == uv.w && g[0].h == uv.h && g[0].x == uv.x, "same glyph")
	}

	// Fills the pool of kept words several times over with long ones.
	@(test)
	test_kept_words_never_run_out_of_room :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !diri_os_headless_init(2.0, 1.0) do return
		defer cb_atlas_empty()
		word :: proc(buf: []u8, i: int) -> string {
			s := fmt.bprintf(buf, "w%d_", i)
			for j in len(s) ..< 120 do buf[j] = 'a' + u8((i * 7 + j * (1 + i % 5)) % 26)
			return string(buf[:120])
		}
		buf: [128]u8
		N :: 14000 // 180 places of 4 bytes each: 2.4 pools
		shapes: [2][128]Shaped_Glyph
		for i in 0 ..< N {
			w := word(buf[:], i)
			_ = diri_os_width_warm(raw_data(w), i32(len(w)), 13.5, 0, true)
			if i % 500 == 0 || i == N - 1 do testing.expectf(t, diri_os_run_kept(raw_data(w), i32(len(w)), 13.5, 0), "word %d is kept", i)
		}
		recent := 0
		for i in N - 2500 ..< N {
			w := word(buf[:], i)
			if diri_os_run_kept(raw_data(w), i32(len(w)), 13.5, 0) do recent += 1
		}
		testing.expectf(t, recent == 2500, "the last half is still there when a half starts over (%d of 2500)", recent)
		// What is drawn from the pool is what CoreText gives: no word got another's glyphs.
		for i in ([]int{N - 1, N - 900, N - 2400}) {
			w := word(buf[:], i)
			wk, wf: f32
			nk := diri_os_shape_text(raw_data(w), 120, 13.5, 0, 0, raw_data(shapes[0][:]), 128, &wk)
			longer := strings.concatenate({w, "          "}, context.temp_allocator) // too long to keep: shaped in full
			nf := diri_os_shape_text(raw_data(longer), i32(len(longer)), 13.5, 0, 0, raw_data(shapes[1][:]), 128, &wf)
			if !testing.expect_value(t, nk, nf) do continue
			for j in 0 ..< int(nk) do if !testing.expectf(t, shapes[0][j].u0 == shapes[1][j].u0 && abs(shapes[0][j].x - shapes[1][j].x) < 0.3, "word %d, glyph %d", i, j) do break
		}
	}
}

// ── Open and folded paths ────────────────────────────────────────────────────

@(test)
test_folds_belong_to_one_repository :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	v: Diff_View
	defer {delete(v.expand); delete(v.collapsed); delete(v.ccollapsed)}
	ws_set(v.cwd[:], &v.cwd_len, "/w/one")
	path_keys_set(&v.expand, dv_key(&v, "README.md", 0), [2]i32{20, 0})
	path_keys_toggle(&v.collapsed, dv_key(&v, "README.md"))
	testing.expect_value(t, v.expand[dv_key(&v, "README.md", 0)], [2]i32{20, 0})
	testing.expect_value(t, v.expand[dv_key(&v, "README.md", 1)], [2]i32{0, 0})
	ws_set(v.cwd[:], &v.cwd_len, "/w/two")
	testing.expect_value(t, v.expand[dv_key(&v, "README.md", 0)], [2]i32{0, 0})
	testing.expect(t, !v.collapsed[dv_key(&v, "README.md")], "open in the other repository")
	ws_set(v.cwd[:], &v.cwd_len, "/w/one")
	testing.expect(t, v.collapsed[dv_key(&v, "README.md")], "still folded in its own")
	path_keys_toggle(&v.collapsed, dv_key(&v, "README.md"))
	testing.expect_value(t, len(v.collapsed), 0)

	// Room is made from other repositories first, then from this one.
	one, two := path_root("/w/one"), path_root("/w/two")
	for i in 0 ..< PATH_KEYS_MAX / 2 do path_keys_set(&v.collapsed, path_key(one, fmt.tprintf("src/%d.odin", i)), true)
	for i in 0 ..< PATH_KEYS_MAX * 3 {
		path_keys_set(&v.collapsed, path_key(two, fmt.tprintf("src/%d.odin", i)), true)
		if i == PATH_KEYS_MAX / 2 do testing.expect(t, v.collapsed[path_key(two, "src/0.odin")] && !v.collapsed[path_key(one, "src/0.odin")], "the repository not on screen goes first")
		if !testing.expect(t, len(v.collapsed) <= PATH_KEYS_MAX, "bounded") do return
	}
	testing.expect(t, v.collapsed[path_key(two, fmt.tprintf("src/%d.odin", PATH_KEYS_MAX * 3 - 1))], "the newest is there")
}

// ── Remote origins ───────────────────────────────────────────────────────────

@(test)
test_changed_git_remote_is_read_again :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_remote is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	remote_origins_destroy()
	defer remote_origins_destroy()
	base, _ := os.temp_dir(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-origin-%d", strings.trim_right(base, "/"), time.tick_now()._nsec)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", dir))
	defer os.remove_all(dir)
	set :: proc(dir, url: string) {
		_ = os.write_entire_file(fmt.tprintf("%s/.git/config", dir), transmute([]u8)fmt.tprintf("[remote \"origin\"]\n\turl = %s\n", url))
	}
	now := time.tick_now()
	later :: proc(now: time.Tick, d: time.Duration) -> time.Tick {return time.Tick{now._nsec + i64(d)}}
	testing.expect_value(t, remote_project_origin_at(dir, now), "") // no remote yet
	set(dir, "git@github.com:acme/parser.git")
	testing.expect_value(t, remote_project_origin_at(dir, later(now, time.Second)), "")
	testing.expect_value(t, remote_project_origin_at(dir, later(now, REMOTE_ORIGIN_TTL)), rp.origin_key("git@github.com:acme/parser.git", context.temp_allocator))
	set(dir, "git@github.com:acme/lexer.git")
	testing.expect_value(t, remote_project_origin_at(dir, later(now, 2 * REMOTE_ORIGIN_TTL)), rp.origin_key("git@github.com:acme/lexer.git", context.temp_allocator))
	for i in 0 ..< REMOTE_ORIGINS_MAX + 50 do _ = remote_project_origin_at(fmt.tprintf("/nowhere-diri/%d", i), later(now, 2 * REMOTE_ORIGIN_TTL + time.Duration(i + 1)))
	testing.expect_value(t, len(g_remote.origins), REMOTE_ORIGINS_MAX)
	testing.expect(t, dir not_in g_remote.origins, "the one read longest ago left")
}

// ── To-dos and plans ─────────────────────────────────────────────────────────

@(test)
test_agent_events_forget_closed_threads :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	open := make([dynamic]Store_Thread, context.temp_allocator)
	append(&open, Store_Thread{id = "t-cb-open"}, Store_Thread{id = "t-cb-archived", archived = true})
	todos := make([dynamic]Agent_Todo, 0, 1, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Check the spacing"})
	evs := [1]Agent_Event{{kind = .Todos, todos = todos}}
	agent_events_apply("t-cb-open", evs[:])
	agent_events_apply("t-cb-archived", evs[:])
	defer agent_events_clear_thread("t-cb-open")
	peak := 0
	for i in 0 ..< 500 {
		agent_events_apply(fmt.tprintf("t-cb-%d", i), evs[:])
		agent_events_forget_closed(open[:])
		peak = max(peak, len(g_agent_events))
	}
	testing.expectf(t, peak <= len(open) + AGENT_EVENTS_KEEP_CLOSED + 1, "%d kept", peak)
	testing.expect(t, agent_events_for_thread("t-cb-open") != nil, "an open chat keeps its to-dos")
	testing.expect(t, "t-cb-archived" not_in g_agent_events, "an archived one reads them again")
	agent_events_forget_closed(nil)
	for i in 0 ..< 500 do agent_events_clear_thread(fmt.tprintf("t-cb-%d", i))
}

// ── Images in sent messages, across the wire ─────────────────────────────────

// As a daemon from before the fields writes it.
@(private = "file")
cb_strip :: proc(line: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	rest := line
	for {
		i := strings.index(rest, `,"refs_`)
		if i < 0 do break
		strings.write_string(&sb, rest[:i])
		rest = rest[i + 1:]
		n := strings.index_byte(rest, ':') + 2 // past the opening quote
		rest = rest[n + strings.index_byte(rest[n:], '"') + 1:]
	}
	strings.write_string(&sb, rest)
	return strings.to_string(sb)
}

@(private = "file")
cb_send :: proc(c: ^Daemon_Client, line: string, old: bool) {_ = daemon_client_apply_line(c, old ? cb_strip(line) : line)}

// Only att_refs changes in an old message: the app notices. With a daemon or an app that doesn't know
// the new fields, everything still checks out as before, and nothing is fetched in circles.
@(test)
test_state_tail_notices_att_refs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	for old_daemon in ([]bool{false, true}) {
		d: Daemon
		store_state_init(&d.state)
		defer {store_state_destroy(&d.state); state_tail_sent_destroy(&d)}
		c: Daemon_Client
		daemon_client_init(&c, "", "", "")
		defer daemon_client_destroy(&c)
		th := Store_Thread{id = strings.clone("t"), title = strings.clone("Chat"), model_id = strings.clone("claude-opus-5-5"), live_from = -1, steer_ok = true}
		for i in 0 ..< 60 {
			m := Store_Message{from_user = i % 2 == 0, model_id = strings.clone("claude-opus-5-5"), text = fmt.aprintf("Message %d [Image 1] %s", i, strings.repeat("word ", 300, context.temp_allocator)), started_at = i64(i + 1)}
			if i == 0 do append(&m.attachments, strings.clone("/tmp/a.png"))
			append(&th.messages, m)
		}
		append(&d.state.threads, th)
		fetch :: proc(d: ^Daemon, c: ^Daemon_Client, old: bool) -> (pages: int) {
			for c.state.threads[0].load_from > 0 && pages < 100 {
				cb_send(c, daemon_history_line(d, "t", c.state.threads[0].load_from), old)
				pages += 1
			}
			return
		}
		cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{}), old_daemon)
		testing.expect(t, fetch(&d, &c, old_daemon) > 0, "older messages come in pages")
		cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}), old_daemon)
		testing.expect_value(t, fetch(&d, &c, old_daemon), 0)

		d.state.threads[0].messages[0].att_refs = ATT_REFS_V1
		cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{sent = &d.tail_sent}), old_daemon)
		got := fetch(&d, &c, old_daemon)
		testing.expectf(t, (got > 0) == !old_daemon, "fetched %d pages (old daemon: %v)", got, old_daemon)
		testing.expect_value(t, c.state.threads[0].messages[0].att_refs, old_daemon ? 0 : ATT_REFS_V1)
		for _ in 0 ..< 3 {
			cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{}), old_daemon)
			testing.expect_value(t, fetch(&d, &c, old_daemon), 0)
		}
		// The daemon is updated under a running app: what it has is checked once more, then settles.
		if old_daemon {
			cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{}), false)
			_ = fetch(&d, &c, false)
			testing.expect_value(t, c.state.threads[0].messages[0].att_refs, ATT_REFS_V1)
			cb_send(&c, daemon_build_state_event(&d, tail = &State_Tail{}), false)
			testing.expect_value(t, fetch(&d, &c, false), 0)
		}
	}
}

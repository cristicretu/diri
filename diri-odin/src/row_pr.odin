package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "base:runtime"

// ── Merged, at the right end of a sidebar row ────────────────────────────────
// A chat with nothing left to merge says so where its other marks stand (row_marks.odin), once it has
// nothing more pressing to say: at least one pull request merged, none still open. Several of them are
// counted on the row's card (row_card.odin).
//
// The last one merged while the app watched: the branch runs into the trunk, once. Cost: half a second of frames per
// merge seen on screen, then nothing. Reduce Motion: the mark is simply there.

ROW_PR_S :: f32(0.5)
ROW_PR_QUIET :: f32(0.3)

// The records of pr_tracking.odin by agent index, looked up again only when either side changed.
@(private = "file")
g_row_pr: struct {
	gen:  int,
	rows: u64,
	rec:  [MAX_AGENTS]i16, // index in g_prt + 1; 0 = no mark
}

// Merged something and left nothing open. A full record may be missing one that is, so it never says so.
row_pr_is_merged :: proc(r: ^Prt_Thread) -> bool {
	if r.pr_count >= PRT_MAX_PRS do return false
	n := prt_count_states(r)
	return n[.Merged] > 0 && n[.Open] + n[.Draft] + n[.Unknown] == 0
}

// `new` is `old` read again: did the last open one just merge?
row_pr_just_merged :: proc(old, new: ^Prt_Thread) -> bool {
	return row_pr_is_merged(new) && !row_pr_is_merged(old) && prt_count_states(new)[.Merged] > prt_count_states(old)[.Merged] && old.pr_count > 0
}

// The record of row `idx` when the row should say merged, else nil.
row_pr_merged :: proc(app: ^App_State, idx: int) -> ^Prt_Thread {
	if idx < 0 || idx >= min(app.agent_count, MAX_AGENTS) do return nil
	g := &g_row_pr
	if g.gen != g_prt_gen || g.rows != app.sbg.fp_struct {
		g.gen, g.rows = g_prt_gen, app.sbg.fp_struct
		g.rec = {}
		for k in 0 ..< g_prt_count do if row_pr_is_merged(&g_prt[k]) {
			id := prt_str(g_prt[k].id_buf[:], g_prt[k].id_len)
			for i in 0 ..< min(app.agent_count, MAX_AGENTS) do if agent_id(&app.agents[i]) == id {
				g.rec[i] = i16(k + 1)
				break
			}
		}
	}
	k := int(g.rec[idx])
	return k > 0 ? &g_prt[k - 1] : nil
}

// True while the branch is on its way.
row_pr_draw :: proc(dl: ^Draw_List, r: ^Prt_Thread, cx, cy: f32, th: ^Theme, emph: bool) -> bool {
	p: f32 = 1
	if r.merged_at > 0 && !g_marks_still do p = clamp(f32(g_edge.t - r.merged_at) / ROW_PR_S, 0, 1)
	c := ws_pr_state_color(.Merged, th)
	if !emph { // recedes with its title. Mixed, not see-through: its parts overlap
		bg := surface_color(th, 0)
		for k in 0 ..< 3 do c[k] += (bg[k] - c[k]) * ROW_PR_QUIET
	}
	row_pr_shape(dl, cx, cy, p, c)
	return p < 1
}

// The trunk with a commit at each end, and the branch that came in from the right; `p` = how far it has come.
row_pr_shape :: proc(dl: ^Draw_List, cx, cy, p: f32, c: Color) {
	LINE :: f32(1.4)
	DOT :: f32(4.4)
	STEPS :: 10
	dot :: proc(dl: ^Draw_List, at: [2]f32, d: f32, c: Color) {
		draw_rect(dl, Rect{at.x - d * 0.5, at.y - d * 0.5, d, d}, c, d * 0.5)
	}
	o := [2]f32{cx, cy}
	top, bot, tip := o + {-3.6, -4.3}, o + {-3.6, 4.3}, o + {3.8, 1.2}
	draw_line_piece(dl, top, bot, LINE, LINE, 0, 0, 0, c)
	dot(dl, top, DOT, c)
	dot(dl, bot, DOT, c)
	dot(dl, tip, DOT * min(1, 0.4 + p * 3), c)
	q := 1 - (1 - p) * (1 - p) * (1 - p)
	c1, c2 := o + {0.2, 1.2}, o + {-3.6, 0.2}
	a := tip
	for i in 1 ..= STEPS {
		t := min(f32(i) / STEPS, q)
		u := 1 - t
		b := tip * (u * u * u) + c1 * (3 * u * u * t) + c2 * (3 * u * t * t) + top * (t * t * t)
		draw_line_piece(dl, a, b, LINE, LINE, 0, 0, 0, c)
		if t >= q do break
		a = b
	}
}

@(private = "file")
rp_put :: proc(id: string, states: ..Pr_State, merged_at: f64 = 0) {
	r := &g_prt[g_prt_count]
	g_prt_count += 1
	r^ = {merged_at = merged_at, pr_count = len(states)}
	ws_set(r.id_buf[:], &r.id_len, id)
	for s, i in states {
		r.prs[i] = {number = 412 + i, state = s}
		ws_set(r.prs[i].url_buf[:], &r.prs[i].url_len, fmt.tprintf("https://github.com/acme/parser/pull/%d", 412 + i))
	}
	g_prt_gen += 1
}

// Through the real app_frame. DIRI_SIDEBAR_PNG=<dir> also writes the frames.
@(test)
test_row_pr_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/row-pr-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg = {}
		g_app.sidebar_scroll = {}
		g_prt_count, g_prt_last_tick, g_prt_dirty = 0, -10, false
		g_prt_gen += 1
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	titles := [?]string{"Copy-paste bug in chat", "PR review and visual update", "Reviewing the attached images", "Retry on 429", "Trim the bundle", "Work out why the nightly import skips every third row", "Fix the login race", "Pricing page copy", "Broken footer links", "Profile cold start"}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s"}}],"threads":[`, home)
	now := diri_now_unix()
	for title, i in titles do fmt.sbprintf(&b, `%s{{"id":"p-%d","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","running":false,"updated_at":%d,"messages":[]}}`, i > 0 ? "," : "", i, title, home, now - i64(i) * 600)
	strings.write_string(&b, "]}")
	if !sc_load(t, home, strings.to_string(b), "p-0") do return

	g_frame_test_dt = 1.0 / 60 // frame_clock.odin
	defer g_frame_test_dt = 0
	g_prt_last_tick = 1e18 // the records below are the test's: nothing is loaded, read or saved
	g_prt_count = 0
	idx :: proc(n: int) -> int {return find_agent_idx_by_id(&g_app, fmt.tprintf("p-%d", n))}
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		g_app.sbg.show_all[0] = true
		sbg_mark_dirty(&g_app, false)
		g_prt_count = 0
		rp_put("p-0", .Merged)
		rp_put("p-1", .Open, .Merged)
		rp_put("p-3", .Merged, .Merged, .Merged)
		rp_put("p-4", .Open)
		rp_put("p-5", .Merged, .Closed)
		rp_put("p-6", .Merged)
		rp_put("p-7", .Merged)
		rp_put("p-8", .Closed)
		rp_put("p-9", .Merged, .Merged, .Merged, .Merged) // as many as are kept: there may be more
		g_app.agents[idx(6)].unread = .Reply
		g_app.agents[idx(6)].status_completed_at = now
		g_app.agents[idx(7)].turn = .Working
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(90)
		for n in 0 ..< len(titles) do testing.expectf(t, (row_pr_merged(&g_app, idx(n)) != nil) == (n == 0 || n == 3 || n >= 5 && n <= 7), "p-%d", n)
		name := dark ? "dark" : "light"
		sc_shot(fmt.tprintf("pr-%s-rest", name))

		// The last open one of p-1 merges while the app watches: it moves, then stands still.
		g_prt_job.kind = .Poll
		g_prt_job.out = g_prt[1]
		g_prt_job.out.prs[0].state = .Merged
		prt_job_done(nil)
		testing.expect(t, g_prt[1].merged_at == g_edge.t && g_prt[0].merged_at == 0, "only the one seen merging moves")
		sc_settle(1)
		testing.expect(t, row_pr_merged(&g_app, idx(1)) == &g_prt[1], "seen at once")
		for i in 0 ..< 36 {
			sc_shot(fmt.tprintf("pr-%s-merge-%02d", name, i))
			sc_settle(1)
		}
		sc_settle(60)
		sc_shot(fmt.tprintf("pr-%s-merged", name))

		sg := sc_geom()
		r, _ := sidebar_find_agent_rect(&sg, idx(1))
		sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w - 60, y = r.y + r.h * 0.5})
		sc_settle(10)
		sc_shot(fmt.tprintf("pr-%s-hover", name))
		r, _ = sidebar_find_agent_rect(&sg, idx(3))
		sc_frame(Event{kind = .Mouse_Move, x = r.x + 60, y = r.y + r.h * 0.5})
		sc_settle(120)
		sc_shot(fmt.tprintf("pr-%s-card", name))
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		g_app.agents[idx(7)].turn = .Idle
	}
}

@(test)
test_prt_poll_due :: proc(t: ^testing.T) {
	now := i64(1_000_000_000)
	testing.expect(t, prt_poll_due(now, now - 3600, now - PRT_POLL_SECS))
	testing.expect(t, !prt_poll_due(now, now - 3600, now - PRT_POLL_SECS + 1))
	testing.expect(t, !prt_poll_due(now, now - 2 * 86400, now - PRT_POLL_SECS), "older chats: seldom")
	testing.expect(t, prt_poll_due(now, now - 2 * 86400, now - PRT_POLL_OLD_SECS))
	testing.expect(t, !prt_poll_due(now, now - 4 * 86400, 0), "closed by itself by now")
}

@(test)
test_row_pr_just_merged :: proc(t: ^testing.T) {
	rec :: proc(states: ..Pr_State) -> (r: Prt_Thread) {
		r.pr_count = len(states)
		for s, i in states do r.prs[i].state = s
		return
	}
	just :: proc(old, new: Prt_Thread) -> bool {
		o, n := old, new
		return row_pr_just_merged(&o, &n)
	}
	testing.expect(t, just(rec(.Open), rec(.Merged)))
	testing.expect(t, just(rec(.Draft, .Merged), rec(.Merged, .Merged)))
	testing.expect(t, !just(rec(.Open, .Open), rec(.Open, .Merged)), "one still open")
	testing.expect(t, !just(rec(.Open, .Merged), rec(.Closed, .Merged)), "closed, not merged: the mark is simply there")
	testing.expect(t, !just(rec(.Merged), rec(.Merged)) && !just(rec(), rec(.Merged)), "merged before we looked")
}

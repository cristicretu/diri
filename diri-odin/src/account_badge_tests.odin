package diri

import "base:runtime"
import "core:fmt"
import "core:image/png"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
ab_move :: proc(x, y: f32, mods: u32 = 0) {sc_frame(Event{kind = .Mouse_Move, x = x, y = y, mods = mods})}

@(private = "file")
ab_away :: proc() {
	ab_move(700, 120)
	sc_settle(20)
}

@(private = "file")
ab_mid :: proc(r: Rect) -> (x, y: f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

@(private = "file")
ab_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(2)
}

@(private = "file")
ab_add :: proc(id, name: string, p := Agent_Provider.Claude, twin := "") {
	append(&g_accounts_view.store.accounts, Account{id = strings.clone(id), name = strings.clone(name), provider = p, has_login = true, twin = strings.clone(twin)})
}

@(private = "file")
ab_left :: proc(id: string, left: f64, back: i64 = 0) {
	pl := limits_of(.Claude, id, add = true)
	pl^ = {checked_at = diri_now_unix()}
	w := limits_find_or_add(pl, "five_hour")
	w.used_pct, w.resets_at, w.limited = 100 - left, back, left <= 0
}

@(private = "file")
ab_on :: proc() -> string {
	b := acct_live(&g_app)
	return b.on ? b.a.id : ""
}

// Left to right as the list has them, nearest the logo first.
@(private = "file")
ab_list :: proc() -> string {
	names := make([dynamic]string, 0, 8, context.temp_allocator)
	for r in acct_rows(acct_live(&g_app)) do append(&names, r.out ? fmt.tprintf("(%s)", r.a.id) : r.a.id)
	return strings.join(names[:], " ", context.temp_allocator)
}

@(private = "file")
Ab_Env :: struct {
	home, saved, data: string,
	peer:    i32,
	store:   Accounts_Store,
	limits:  Limits_State,
	cat:     []Effort_Set,
	skin:    Skin_Id,
}

@(private = "file")
ab_begin :: proc(t: ^testing.T, e: ^Ab_Env, name: string) -> bool {
	e.saved, e.data, e.skin = test_home_save(), g_test_data_dir, g_app.skin
	e.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	swap_big(&e.store, &g_accounts_view.store)
	swap_big(&e.limits, &g_limits)
	g_acct = {}
	e.peer = -1
	wl_remove_tree(e.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin/favicons", e.home))
	g_test_data_dir = fmt.aprintf("%s/.diri-odin", e.home)
	os.set_env("HOME", e.home)
	dir, has := os.lookup_env("DIRI_ACCOUNT_PNG", context.allocator)
	g_sc.png = has ? dir : ""
	diri_os_wake_owner_only(true)
	acct_icons_reset()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	g_sc.talk = true
	if !sc_reset(t, e.home) do return false
	g_frame_now = diri_os_frame_time()
	g_frame_test_dt = 1.0 / 60
	g_mln = {at = -1, look = -1}
	e.peer = ac_connect(&g_app.client)
	if !testing.expect(t, e.peer >= 0, "socketpair") do return false
	sc_settle()
	_ = ac_drain(e.peer)
	return true
}

@(private = "file")
ab_end :: proc(e: ^Ab_Env) {
	ac_disconnect(&g_app.client, e.peer)
	acp_test_unlock_dirs()
	diri_os_wake_owner_only(false)
	g_sc.talk, g_sc.png = false, ""
	g_app.beh.overlay_count = 0
	acct_shut()
	acct_icons_reset()
	s := &g_accounts_view.store
	accounts_clear(s)
	delete(s.accounts)
	delete(s.space_assigns)
	delete(s.host_assigns)
	swap_big(&e.store, &g_accounts_view.store)
	swap_big(&e.limits, &g_limits)
	g_acct = {}
	spaces_reset()
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	g_app.dark_mode, g_app.skin = true, e.skin
	g_frame_test_dt = 0
	g_app.clock_start_s = diri_os_media_time() - g_app.elapsed_sec
	composer_blur_frame_begin()
	delete(g_test_data_dir)
	g_test_data_dir = e.data
	wl_remove_tree(e.home)
	delete(e.home)
	test_home_restore(e.saved)
}

// An icon file as a site has it: a diagonal stroke, on a ground or on nothing.
@(private = "file")
ab_tiff :: proc(path: string, ground, ink: [4]u8) {
	N :: 64
	b := make([dynamic]u8, 0, 200 + N * N * 4, context.temp_allocator)
	u16le :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8))}
	u32le :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}
	append(&b, 'I', 'I', 42, 0)
	u32le(&b, 8)
	TAGS := [?][4]int{{256, 3, 1, N}, {257, 3, 1, N}, {258, 3, 4, 134}, {259, 3, 1, 1}, {262, 3, 1, 2}, {273, 4, 1, 142}, {277, 3, 1, 4}, {278, 3, 1, N}, {279, 4, 1, N * N * 4}, {338, 3, 1, 2}}
	u16le(&b, len(TAGS))
	for tag in TAGS {
		u16le(&b, tag[0])
		u16le(&b, tag[1])
		u32le(&b, tag[2])
		u32le(&b, tag[3])
	}
	u32le(&b, 0)
	for _ in 0 ..< 4 do u16le(&b, 8)
	for y in 0 ..< N do for x in 0 ..< N {
		c := abs(x - y) < 9 && x > 12 && x < 52 ? ink : ground
		append(&b, c[0], c[1], c[2], c[3])
	}
	_ = os.write_entire_file(path, b[:])
}

@(private = "file")
ab_icon :: proc(domain: string, ground, ink: [4]u8) -> bool {
	dir := diri_data_dir(context.temp_allocator)
	raw := fmt.tprintf("%s/raw.tiff", dir)
	ab_tiff(raw, ground, ink)
	return diri_os_account_icon_make(strings.clone_to_cstring(raw, context.temp_allocator), fmt.ctprintf("%s/favicons/account-%s.png", dir, domain))
}

// The badge, its list and what they do, through the real app_frame. DIRI_ACCOUNT_PNG=<dir> also writes the frames.
@(test)
test_account_badge_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ab_Env
	defer ab_end(&e)
	if !ab_begin(t, &e, "account-badge") do return
	when ODIN_OS == .Darwin {
		testing.expect(t, ab_icon("northwind.co", {29, 106, 174, 255}, {255, 255, 255, 255}))
		testing.expect(t, ab_icon("lumen.studio", {}, {240, 189, 44, 255}))
	}
	st := &g_accounts_view.store
	label :: proc() -> f32 {return chip_label_x(model_chip(model_current(&g_app), true))}

	// One login, even signed in to twice: the mark as it always was, and nothing to open.
	ab_add("claude-default", "mara@northwind.co")
	ab_add("claude-5", "mara@northwind.co", twin = "claude-default")
	st.active[.Claude] = strings.clone("claude-default")
	sc_settle(5)
	testing.expect(t, !acct_live(&g_app).on && label() == COMPOSER_CHIP_LABEL_X)
	sc_shot("a0-one")

	// Two: a badge. Crossing the logo opens nothing, resting on it does, and leaving closes it.
	ab_add("claude-2", "mara.ito@gmail.com")
	ab_left("claude-default", 62)
	ab_left("claude-2", 91)
	ab_away()
	testing.expect_value(t, ab_on(), "claude-default")
	testing.expect_value(t, label(), COMPOSER_CHIP_LABEL_X + ACCT_LABEL_MORE)
	sc_shot("a1-two")
	x, y := ab_mid(g_acct.mark_r)
	ab_move(x, y)
	sc_settle(3)
	ab_away()
	testing.expect(t, !g_acct.open, "only crossed")
	ab_move(x, y)
	sc_settle(20)
	testing.expect(t, g_acct.open && g_acct.sp.value > 0.95, "rested on")
	testing.expect(t, g_tip.cand_id == 0, "its list is its tooltip")
	sc_shot("a2-list")
	card := g_acct.r
	testing.expect(t, card.y + card.h <= g_acct.mark_r.y && card.x >= 0)
	// Over to the list: it stays.
	rx, ry := ab_mid(acct_row_rect(0))
	for i in 1 ..= 10 do ab_move(x + (rx - x) * f32(i) / 10, y + (ry - y) * f32(i) / 10)
	sc_settle(20)
	testing.expect(t, g_acct.open)
	ab_away()
	testing.expect(t, !g_acct.open && g_acct.r == {}, "left")

	// A click goes to the one used last, and again back. The draft and the focus stay.
	sc_text("keep this")
	_ = ac_drain(e.peer)
	ab_click(x, y)
	testing.expect_value(t, ab_on(), "claude-2")
	testing.expect(t, strings.contains(ac_drain(e.peer), `{"op":"accounts_use","id":"claude-2"}`))
	testing.expect(t, g_acct.open && !behavior_is_open(&g_app.beh, ID_MODE_MENU), "it shows what it did, not the models")
	sc_settle(3)
	sc_shot("a3-clicked")
	ab_click(x, y)
	testing.expect_value(t, ab_on(), "claude-default")
	for _ in 0 ..< 3 do ab_click(x, y)
	testing.expect_value(t, ab_on(), "claude-2")
	testing.expect(t, field_str(&g_app.composer_field) == "keep this" && g_app.beh.focused_id == ID_COMPOSER_INPUT)
	sc_text("!")
	testing.expect(t, !g_acct.open, "writing closes it")
	field_clear(&g_app.composer_field)
	ab_away()

	// Three: the last one used is nearest. Press, slide to another, let go.
	ab_add("claude-3", "ops@lumen.studio")
	ab_left("claude-3", 35)
	testing.expect_value(t, ab_list(), "claude-default claude-3")
	ab_move(x, y)
	sc_settle(20)
	sc_shot("a4-three")
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	rx, ry = ab_mid(acct_row_rect(1))
	for i in 1 ..= 8 do ab_move(x + (rx - x) * f32(i) / 8, y + (ry - y) * f32(i) / 8)
	sc_shot("a5-slid")
	sc_frame(Event{kind = .Mouse_Up, x = rx, y = ry})
	testing.expect_value(t, ab_on(), "claude-3")
	testing.expect(t, !g_acct.open && !g_app.mouse_down)
	sc_settle(5)
	testing.expect_value(t, ab_list(), "claude-2 claude-default")
	// Let go outside: nothing.
	ab_away()
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	ab_move(700, 300)
	sc_frame(Event{kind = .Mouse_Up, x = 700, y = 300})
	testing.expect_value(t, ab_on(), "claude-3")

	// ⌘⇧A is the click; held, A steps on. Escape leaves it.
	key := Event{kind = .Key_Down, key = .A, mods = MOD_CMD | MOD_SHIFT}
	up := Event{kind = .Key_Up, mods = 0, phase = KEY_PHASE_MOD_RELEASE}
	sc_frame(key)
	testing.expect(t, g_acct.open && ab_on() == "claude-3", "waits for the release")
	sc_settle(6)
	sc_shot("a6-keys")
	sc_frame(up)
	testing.expect(t, ab_on() == "claude-2" && !g_acct.open)
	sc_frame(key)
	held := key
	held.phase = KEY_PHASE_REPEAT
	for _ in 0 ..< 4 do sc_frame(held) // held down: no spinning
	sc_frame(key)
	sc_frame(up)
	testing.expect_value(t, ab_on(), "claude-default")
	sc_frame(key)
	sc_frame(Event{kind = .Key_Down, key = .Escape, mods = MOD_CMD | MOD_SHIFT})
	sc_frame(up)
	testing.expect(t, ab_on() == "claude-default" && !g_acct.open)

	// Out of room: at the far end, and never taken. All out: a click does nothing.
	now := diri_now_unix()
	ab_left("claude-2", 0, now + 3600)
	testing.expect_value(t, ab_list(), "claude-3 (claude-2)")
	ab_left("claude-default", 12)
	ab_away()
	sc_shot("b0-low")
	ab_move(x, y)
	sc_settle(20)
	sc_shot("b1-low-list")
	rx, ry = ab_mid(acct_row_rect(1))
	ab_move(rx, ry)
	ab_click(rx, ry)
	testing.expect_value(t, ab_on(), "claude-default")
	ab_left("claude-3", 0, now + 7200)
	ab_left("claude-default", 0, now + 9000)
	ab_away()
	ab_click(x, y)
	testing.expect_value(t, ab_on(), "claude-default")
	sc_settle(20)
	sc_shot("b2-all-out")
	ab_away()
	sc_shot("b3-all-out-rest")
	ab_left("claude-default", 62)
	ab_left("claude-2", 91)
	ab_left("claude-3", 35)

	// It moves on by itself at a limit: the badge follows, and the one before is the last used.
	replace_str(&st.active[.Claude], "claude-3")
	sc_settle(2)
	testing.expect(t, g_acct.pop.target > 0, "the change is seen")
	sc_settle(30)
	testing.expect_value(t, acct_rows(acct_live(&g_app))[0].a.id, "claude-default")
	replace_str(&st.active[.Claude], "claude-default")
	sc_settle(30)

	// While a reply is written the list says when it changes.
	th := app_active_store_thread(&g_app)
	th.running = true
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "Changes with your next message")
	th.running = false
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "For every Claude chat")

	// A server with a login of its own has no badge; one set to an account shows it and doesn't switch.
	th.host = "build-01"
	accounts_host_set(st, "build-01", .Claude, HOST_ACCOUNT_OWN)
	testing.expect_value(t, ab_on(), "")
	accounts_host_set(st, "build-01", .Claude, "claude-3")
	testing.expect_value(t, ab_on(), "claude-3")
	testing.expect_value(t, acct_tip(.EN, acct_live(&g_app)), "ops@lumen.studio on build-01")
	acct_take(&g_app, acct_live(&g_app), accounts_find(st, "claude-2"))
	testing.expect_value(t, ab_on(), "claude-3")
	ab_away()
	ab_click(x, y)
	testing.expect(t, !g_acct.open && behavior_is_open(&g_app.beh, ID_MODE_MENU), "there the whole button is the model's")
	sc_key(.Escape)
	sc_settle(20)
	accounts_host_set(st, "build-01", .Claude, "")
	th.host = ""

	// Light, other skins, and two of one company: letters.
	g_app.dark_mode = false
	sc_settle(3)
	ab_move(x, y)
	sc_settle(20)
	sc_shot("c0-light")
	ab_add("claude-6", "max@northwind.co")
	sc_settle(3)
	sc_shot("c1-same-company")
	if len(g_sc.png) > 0 do for id in Skin_Id do if id != .Default && id != .Plugin {
		g_app.skin = id
		ab_away()
		ab_move(ab_mid(g_acct.mark_r))
		sc_settle(25)
		sc_shot(fmt.tprintf("s-%v", id))
	}
	g_app.skin = .Default
	g_app.dark_mode = true
	ab_away()

	// Nine with long names: it scrolls, and the last used is there first.
	for name, i in ([5]string{"customer-success-automation@a-very-long-company-name.com", "dev@harbor.io", "mara@oak.school", "hello@frost.app", "m@inkwell.dev"}) {
		id := fmt.tprintf("claude-%d", 10 + i)
		ab_add(id, name)
		ab_left(id, f64(20 + i * 15))
	}
	for i in 0 ..< 6 do ab_add(fmt.tprintf("claude-%d", 20 + i), fmt.tprintf("team%d@harbor%d.io", i, i))
	sc_settle(3)
	ab_move(x, y)
	sc_settle(20)
	sc_shot("d0-many")
	testing.expect(t, g_acct.list_r.h <= ACCT_LIST_MAX && g_acct.r.y > 0)
	sc_frame(Event{kind = .Scroll, x = g_acct.r.x + 40, y = g_acct.r.y + 120, dy = 2000})
	sc_settle(2)
	sc_shot("d1-scrolled")
	testing.expect(t, g_acct.scroll > 0)
	for _ in 0 ..< 3 do sc_frame()
	ab_away()
}

// The model and then the account, and the other way round.
@(test)
test_account_then_model :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ab_Env
	defer ab_end(&e)
	if !ab_begin(t, &e, "account-model") do return
	st := &g_accounts_view.store
	ab_add("claude-default", "mara@northwind.co")
	ab_add("claude-2", "mara.ito@gmail.com")
	ab_add("codex-1", "mara@northwind.co", .Codex)
	ab_add("codex-2", "mara.ito@gmail.com", .Codex)
	st.active[.Claude], st.active[.Codex] = strings.clone("claude-default"), strings.clone("codex-2")
	picking :: proc() -> bool {return behavior_is_open(&g_app.beh, ID_MODE_MENU)}
	ab_away()
	x, y := ab_mid(g_acct.mark_r)
	first := model_selected_id()
	name_x := g_mln.trigger.x + 60

	// From the open list to the name: the list is gone with the press, not fading over the models.
	ab_move(x, y)
	sc_settle(20)
	testing.expect(t, g_acct.open)
	for i in 1 ..= 5 do ab_move(x + (name_x - x) * f32(i) / 5, y)
	ab_click(name_x, y)
	testing.expect(t, picking() && !g_acct.open && g_acct.r == {})
	sc_settle(20)
	sc_shot("e0-models")

	// With the models up the logo still switches the account, and they stay as they are.
	at := model_line_highlighted()
	for want in ([3]string{"claude-2", "claude-default", "claude-2"}) {
		ab_click(x, y)
		testing.expect(t, picking() && !g_acct.open)
		testing.expect_value(t, ab_on(), want)
	}
	testing.expect_value(t, model_line_highlighted(), at)
	sc_settle(30)
	sc_shot("e1-switched")
	testing.expect_value(t, model_selected_id(), first)
	sc_frame(Event{kind = .Key_Down, key = .A, mods = MOD_CMD | MOD_SHIFT})
	sc_frame(Event{kind = .Key_Up, phase = KEY_PHASE_MOD_RELEASE})
	testing.expect(t, picking() && ab_on() == "claude-default", "the keys too")

	// Another maker's model: its account comes with it, and the name lands where it stays.
	codex := ""
	for m in model_catalog_slice() do if m.provider == .Codex {codex = m.id; break}
	if !testing.expect(t, len(codex) > 0) do return
	cx, cy := ab_mid(model_line_tab_rect("codex"))
	ab_move(cx, cy)
	sc_settle(20)
	sc_shot("e2-codex")
	g, ok := model_line_row(codex)
	if !testing.expect(t, ok) do return
	ab_move(g.hit.x + 20, g.cy)
	sc_settle(3)
	ab_click(g.hit.x + 20, g.cy)
	for i in 0 ..< 6 {
		sc_shot(fmt.tprintf("e3-taken-%d", i))
		sc_frame()
		sc_frame()
	}
	sc_settle(20)
	testing.expect(t, !picking() && model_selected_id() == codex)
	testing.expect_value(t, ab_on(), "codex-2")
	testing.expect(t, g_acct.pop.target == 0, "another agent's badge is not a change")
	// Straight to the logo: its account.
	ab_move(x, y)
	sc_settle(20)
	testing.expect(t, g_acct.open)
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "For every Codex chat")
	sc_shot("e4-codex-list")
	ab_click(x, y)
	testing.expect_value(t, ab_on(), "codex-1")
	testing.expect_value(t, st.active[.Claude], "claude-default")
	ab_away()

	// A new chat, and its split.
	select_agent(&g_app, -1)
	start_new_chat_home(&g_app, 0)
	sc_settle(40)
	testing.expect(t, acct_live(&g_app).on)
	sc_shot("f0-home")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(20)
	if testing.expect(t, split_open_draft(&g_app, .Row), "split") {
		sc_settle(40)
		sc_shot("f1-split")
	}
}

// In a space that names its account the space changes, and what it does at a limit is kept.
@(test)
test_account_badge_in_a_space :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ab_Env
	defer ab_end(&e)
	if !ab_begin(t, &e, "account-space") do return
	st := &g_accounts_view.store
	st.dir = strings.clone(g_test_data_dir)
	for a in ([3][2]string{{"claude-default", "mara@northwind.co"}, {"claude-2", "mara.ito@gmail.com"}, {"claude-3", "ops@lumen.studio"}}) do ab_add(a[0], a[1])
	st.active[.Claude] = strings.clone("claude-default")
	g_spaces.n = 2
	for name, k in ([2]string{"Work", "Home"}) {
		s := &g_spaces.list[k]
		copy(s.id[:], k == 0 ? "aaaaaaaa" : "bbbbbbbb")
		s.name_n = copy(s.name[:], name)
	}
	defer g_spaces.n = 0
	now := diri_now_unix()
	set :: proc() -> (use, backup: string, until: i64) {
		x := space_account_find(&g_accounts_view.store, .Claude, "aaaaaaaa")
		return x.use, x.backup, x.backup_until
	}
	pick :: proc(id: string) {acct_take(&g_app, acct_live(&g_app), accounts_find(&g_accounts_view.store, id))}

	// Both spaces on the app's: a switch is for both.
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "For every Claude chat")
	_ = accounts_space_set(st, "bbbbbbbb", .Claude, "claude-3", "")
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "For spaces without their own account")
	_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", "claude-2")
	testing.expect_value(t, acct_note(.EN, acct_live(&g_app)), "For every chat in Work")

	// To the one it goes on with at a limit: they change places. To a third: that stays as it was.
	pick("claude-2")
	use, backup, until := set()
	testing.expect(t, use == "claude-2" && backup == "claude-default" && until == 0)
	pick("claude-3")
	use, backup, _ = set()
	testing.expect(t, use == "claude-3" && backup == "claude-default")
	testing.expect_value(t, st.active[.Claude], "claude-default")
	testing.expect_value(t, space_account_find(st, .Claude, "bbbbbbbb").use, "claude-3")

	// Out with nothing to go on with: another is borrowed until the reset, and the space keeps its own.
	_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", "")
	accounts_find(st, "claude-default").limited_until = now + 3600
	pick("claude-2")
	use, backup, until = set()
	testing.expect(t, use == "claude-default" && backup == "claude-2" && until == now + 3600)
	b := acct_live(&g_app)
	testing.expect(t, b.a.id == "claude-2" && b.own != nil && b.own.id == "claude-default")
	testing.expect(t, strings.has_prefix(acct_note(.EN, b), "northwind is back "), acct_note(.EN, b))
	ab_away()
	sc_shot("g0-borrowed")
	ab_move(ab_mid(g_acct.mark_r))
	sc_settle(20)
	sc_shot("g1-borrowed-list")
	// A third while borrowing: borrowed instead. Its own can't be taken: it is out.
	pick("claude-3")
	use, backup, _ = set()
	testing.expect(t, use == "claude-default" && backup == "claude-3")
	rows := acct_rows(acct_live(&g_app))
	testing.expect(t, rows[len(rows) - 1].out && rows[len(rows) - 1].a.id == "claude-default")
	// Back at the reset by itself.
	accounts_find(st, "claude-default").limited_until = 0
	testing.expect(t, ab_on() == "claude-default" && acct_live(&g_app).own == nil)

	// "Any other with room" stays that when the space changes account.
	_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", BACKUP_ANY)
	pick("claude-2")
	use, backup, until = set()
	testing.expect(t, use == "claude-2" && backup == BACKUP_ANY && until == 0)
	// One picked while its own is out is for that limit, whatever the space does at the others.
	for lasting in ([2]string{BACKUP_ANY, "claude-3"}) {
		other := lasting == BACKUP_ANY ? "claude-3" : "claude-2" // not the one it went on with by itself
		_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", lasting)
		accounts_find(st, "claude-default").limited_until = now + 3600
		pick(other)
		use, backup, until = set()
		testing.expect(t, use == "claude-default" && backup == other && until == now + 3600)
		testing.expect_value(t, ab_on(), other)
		testing.expect_value(t, space_account_lasting(space_account_find(st, .Claude, "aaaaaaaa")), lasting)
		// And a switch after the reset keeps it too.
		accounts_find(st, "claude-default").limited_until = 0
		pick(other)
		use, backup, until = set()
		testing.expect(t, use == other && backup == lasting && until == 0)
	}

	// Every agent goes by its own: a space with a Claude account of its own says nothing about Codex.
	ab_add("codex-1", "mara@northwind.co", .Codex)
	ab_add("codex-2", "mara.ito@gmail.com", .Codex)
	st.active[.Codex] = strings.clone("codex-1")
	codex :: proc() -> Account_Badge {return acct_badge(&g_app, .Codex, app_active_store_thread(&g_app))}
	testing.expect_value(t, acct_note(.EN, codex()), "For every Codex chat")
	_ = accounts_space_set(st, "aaaaaaaa", .Codex, "codex-1", "codex-2")
	testing.expect_value(t, acct_note(.EN, codex()), "For every chat in Work")
	acct_take(&g_app, codex(), accounts_find(st, "codex-2"))
	x := space_account_find(st, .Codex, "aaaaaaaa")
	testing.expect(t, x.use == "codex-2" && x.backup == "codex-1" && codex().a.id == "codex-2")
	testing.expect_value(t, st.active[.Codex], "codex-1")
	testing.expect_value(t, space_account_find(st, .Claude, "aaaaaaaa").use, "claude-2")
}

@(test)
test_account_icon_domain :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	s.accounts.allocator = context.temp_allocator
	add :: proc(s: ^Accounts_Store, id, name: string, p := Agent_Provider.Claude) {append(&s.accounts, Account{id = id, name = name, provider = p, has_login = true})}
	add(&s, "1", "mara@Northwind.co")
	add(&s, "2", "mara.ito@gmail.com")
	add(&s, "3", "Spare")
	add(&s, "4", "mara@northwind.co", .Codex)
	testing.expect_value(t, acct_domain(&s, &s.accounts[0]), "northwind.co") // another agent's is beside it nowhere
	testing.expect_value(t, acct_domain(&s, &s.accounts[1]), "")
	testing.expect_value(t, acct_domain(&s, &s.accounts[2]), "")
	add(&s, "5", "max@northwind.co")
	testing.expect_value(t, acct_domain(&s, &s.accounts[0]), "")
}

// An icon is round and small here: one with no ground of its own gets one it can be seen on.
@(test)
test_account_icon_plate :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	else {
		defer free_all(context.temp_allocator)
		dir := fmt.tprintf("%s/acct-icon-%d", diri_data_dir(context.temp_allocator), os.get_pid())
		_ = os.make_directory_all(dir)
		defer wl_remove_tree(dir)
		corner :: proc(t: ^testing.T, dir: string, ground, ink: [4]u8) -> [4]u8 {
			raw, out := fmt.tprintf("%s/a.tiff", dir), fmt.tprintf("%s/a.png", dir)
			ab_tiff(raw, ground, ink)
			testing.expect(t, diri_os_account_icon_make(strings.clone_to_cstring(raw, context.temp_allocator), strings.clone_to_cstring(out, context.temp_allocator)))
			img, err := png.load_from_file(out, allocator = context.temp_allocator)
			if !testing.expect(t, err == nil && img.width == 64 && img.channels >= 3) do return {}
			px := img.pixels[:]
			at := (32 * 64 + 2) * img.channels
			return {px[at], px[at + 1], px[at + 2], 255}
		}
		near :: proc(a, b: [4]u8) -> bool {return abs(int(a.r) - int(b.r)) < 8 && abs(int(a.g) - int(b.g)) < 8 && abs(int(a.b) - int(b.b)) < 8}
		testing.expect(t, near(corner(t, dir, {29, 106, 174, 255}, {255, 255, 255, 255}), {29, 106, 174, 255}), "its own")
		testing.expect(t, near(corner(t, dir, {}, {20, 20, 20, 255}), {255, 255, 255, 255}), "light under a dark one")
		testing.expect(t, near(corner(t, dir, {}, {250, 250, 250, 255}), {33, 33, 33, 255}), "dark under a light one")
		ab_tiff(fmt.tprintf("%s/b.tiff", dir), {}, {0, 0, 0, 0})
		testing.expect(t, !diri_os_account_icon_make(fmt.ctprintf("%s/b.tiff", dir), fmt.ctprintf("%s/b.png", dir)), "nothing to see")
	}
}

// Opt-in, it asks the network: DIRI_ICON_LIVE=<domain,domain> stores each one's icon in DIRI_ACCOUNT_PNG.
@(test)
test_account_icon_live :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	domains, dir := os.get_env("DIRI_ICON_LIVE", context.temp_allocator), os.get_env("DIRI_ACCOUNT_PNG", context.temp_allocator)
	if len(domains) == 0 || len(dir) == 0 do return
	for d in strings.split(domains, ",", context.temp_allocator) {
		out := fmt.ctprintf("%s/icon-%s.png", dir, d)
		req := diri_os_account_icon(strings.clone_to_cstring(d, context.temp_allocator), out, true)
		for _ in 0 ..< 500 {
			if os.exists(string(out)) do break
			time.sleep(50 * time.Millisecond)
		}
		testing.expectf(t, req > 0 && os.exists(string(out)), "no icon for %s", d)
	}
}

// Its usage says the space's own account is out before any chat has run into the limit: still only until the reset.
@(test)
test_account_badge_out_by_its_usage :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	e: Ab_Env
	defer ab_end(&e)
	if !ab_begin(t, &e, "account-usage") do return
	st := &g_accounts_view.store
	st.dir = strings.clone(g_test_data_dir)
	for a in ([3][2]string{{"claude-default", "mara@northwind.co"}, {"claude-2", "mara.ito@gmail.com"}, {"claude-3", "ops@lumen.studio"}}) do ab_add(a[0], a[1])
	st.active[.Claude] = strings.clone("claude-3")
	g_spaces.n = 2
	defer g_spaces.n = 0
	copy(g_spaces.list[0].id[:], "aaaaaaaa")
	copy(g_spaces.list[1].id[:], "bbbbbbbb")
	now := diri_now_unix()
	for reset in ([2]i64{now + 3600, 0}) { // 0: it didn't say when
		accounts_find(st, "claude-default").limited_until = 0
		_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", "claude-3")
		ab_left("claude-default", 0, reset)
		acct_take(&g_app, acct_live(&g_app), accounts_find(st, "claude-2"))
		x := space_account_find(st, .Claude, "aaaaaaaa")
		testing.expect(t, x.use == "claude-default" && x.backup == "claude-2" && space_account_lasting(x) == "claude-3")
		if reset > 0 do testing.expect_value(t, x.backup_until, reset)
		else do testing.expect(t, x.backup_until >= now + LIMIT_UNKNOWN_RETRY && x.backup_until <= now + LIMIT_UNKNOWN_RETRY + 60)
		// The next message goes to the one picked, and the first after the reset to its own again.
		testing.expect_value(t, ab_on(), "claude-2")
		testing.expect_value(t, accounts_for_space(st, .Claude, "aaaaaaaa", x.backup_until - 1).use.id, "claude-2")
		testing.expect_value(t, accounts_for_space(st, .Claude, "aaaaaaaa", x.backup_until).use.id, "claude-default")
	}
	// The paused chat offers the same available accounts as the badge.
	_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", "claude-3")
	ab_left("claude-3", 0, now + 3600)
	offered := accounts_view_next_free(.Claude, 0)
	testing.expect(t, offered != nil && offered.id == "claude-2", "skip the exhausted backup")
	ab_left("claude-2", 0, now + 3600)
	testing.expect(t, accounts_view_next_free(.Claude, 0) == nil, "nothing left to offer")
	ab_left("claude-2", 50, now + 3600)
	ab_left("claude-3", 50, now + 3600)

	for pin in ([2]string{HOST_ACCOUNT_OWN, "claude-3"}) {
		_ = accounts_host_set(st, "box", .Claude, pin)
		testing.expect(t, accounts_view_next_free(.Claude, 0, "box") == nil)
		testing.expect(t, accounts_view_next_free(.Claude, 0, "other") != nil)
	}
	// Low isn't out: a switch for good, as ever.
	accounts_find(st, "claude-default").limited_until = 0
	_ = accounts_space_set(st, "aaaaaaaa", .Claude, "claude-default", "claude-3")
	ab_left("claude-default", 4, now + 3600)
	acct_take(&g_app, acct_live(&g_app), accounts_find(st, "claude-2"))
	x := space_account_find(st, .Claude, "aaaaaaaa")
	testing.expect(t, x.use == "claude-2" && x.backup == "claude-3" && x.backup_until == 0)
}

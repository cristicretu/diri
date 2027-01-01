package diri

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// ── Which account answers ────────────────────────────────────────────────────
// A small round badge on the agent's logo in the composer: the company's icon, or a letter. It is there
// only with two accounts to tell apart. The logo is then the account's control and the name beside it
// the model's, and neither gets in the way of the other: with the model names up, a click on the logo
// still switches the account and the names stay.
//
// Pointing at the logo opens the list, which is also its tooltip. A click takes the account used last,
// a press carried to a name takes that one. ⌘⇧A is the same click; held, A steps on and letting go
// takes it. The engine is space_accounts.odin: in a space that names its account the whole space changes.

ACCT_LABEL_MORE :: f32(4) // the model's name starts this much later beside a badge, whatever it shows
ACCT_LOGO       :: f32(16)
ACCT_FACE       :: f32(14)
ACCT_LOW_PCT    :: f64(15)
ACCT_ROW        :: f32(30)
ACCT_PAD        :: f32(5)
ACCT_W_MIN      :: f32(226)
ACCT_W_MAX      :: f32(300)
ACCT_LIST_MAX   :: f32(300)
ACCT_IN_S       :: 0.11 // the pointer is only crossing until then
ACCT_OUT_S      :: 0.16
ACCT_MRU        :: 8

Account_Badge :: struct {
	on:    bool,
	prov:  Agent_Provider,
	a:     ^Account, // the next message's. This frame only: the store may be read again after it
	own:   ^Account, // while another is borrowed: the one whose turn it is. Else nil
	until: i64,      // and when it is back
	space: int,      // the space that names it, -1 = none
	room:  Account_Room,
	host:  string,   // an SSH host that is set to an account: shown, not switched here
	busy:  bool,
	key:   u64,      // whose badge: another chat's is not a change
}

@(private = "file")
Acct_Id :: struct {
	b: [64]u8,
	n: int,
}

@(private = "file")
aid :: proc(i: ^Acct_Id) -> string {return string(i.b[:i.n])}

@(private = "file")
aid_set :: proc(i: ^Acct_Id, s: string) {i.n = copy(i.b[:], s)}

Acct_Row :: struct {
	a:    ^Account,
	room: Account_Room,
	out:  bool,
}

Acct_Switch :: struct {
	open:       bool,
	cycle:      bool, // opened with the keys: letting go of ⌘ takes it
	cycle_mods: u32,
	down:       bool, // pressed on the logo or a name
	sp:         Spring,
	r:          Rect,
	list_r:     Rect,
	mark_r:     Rect, // the logo, where it was drawn
	mark_drawn: Rect,
	in_at:      f64, // the pointer came; < 0: it has to leave first
	out_at:     f64,
	at:         [2]f32,
	hot:        Acct_Id,
	scroll:     f32,
	reveal:     bool,
	pop:        Spring, // the badge coming in after a change
	seen_key:   u64,
	seen:       Acct_Id,
	mru:        [Agent_Provider][ACCT_MRU]Acct_Id,
}

g_acct: Acct_Switch

when ODIN_OS == .Darwin {
	foreign import acct_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign acct_lib {
		diri_os_watch_cmd :: proc(on: bool) ---
	}
}

@(private = "file")
acct_watch_keys :: proc(on: bool) {
	when ODIN_OS == .Darwin && !ODIN_TEST do diri_os_watch_cmd(on)
}

// ── Whose ────────────────────────────────────────────────────────────────────

// Two logins at least, or there is nothing to tell apart.
@(private = "file")
acct_many :: proc(p: Agent_Provider) -> bool {
	n := 0
	for &a in g_accounts_view.store.accounts do if a.provider == p && a.has_login && len(a.twin) == 0 do n += 1
	return n >= 2
}

// `th` nil: the new chat that the home page writes.
acct_badge :: proc(app: ^App_State, p: Agent_Provider, th: ^Store_Thread) -> (b: Account_Badge) {
	if !login_has_accounts(p) || !acct_many(p) do return
	c: Chat_Account
	host := ""
	if th != nil {
		host = th.host
		c = chat_account_of(app, p, th)
		b.key, b.busy = text_hash(th.id), th.running
	} else {
		if hi := g_remote.machine - 1; hi >= 0 && hi < len(g_remote.hosts) do host = g_remote.hosts[hi].name
		c = chat_account_view(p, app.new_chat_group, host)
	}
	if c.use == nil do return
	b.on, b.prov, b.a, b.space = true, p, c.use, c.space
	b.key = b.key * 31 + u64(p) + 1
	if c.borrowed_until > 0 do b.own, b.until = c.own, c.borrowed_until
	if c.host do b.host = host
	b.room = account_room(c.use, diri_now_unix())
	return
}

// The composer in use.
acct_live :: proc(app: ^App_State) -> (b: Account_Badge) {
	p := model_current(app).provider
	if p == .Acp || chip_need_for(app, p) != .None do return
	return acct_badge(app, p, app_active_store_thread(app))
}

@(private = "file")
acct_out :: proc(r: Account_Room) -> bool {return r.known && r.left_pct < 0.5}

@(private = "file")
acct_low :: proc(r: Account_Room) -> bool {return r.known && !acct_out(r) && r.left_pct <= ACCT_LOW_PCT}

@(private = "file")
acct_rank :: proc(p: Agent_Provider, id: string) -> int {
	for &m, i in g_acct.mru[p] do if m.n > 0 && aid(&m) == id do return i
	return ACCT_MRU
}

@(private = "file")
acct_used :: proc(p: Agent_Provider, id: string) {
	m := &g_acct.mru[p]
	at := min(acct_rank(p, id), ACCT_MRU - 1)
	for i := at; i > 0; i -= 1 do m[i] = m[i - 1]
	aid_set(&m[0], id)
}

// The others, nearest the logo first: as they were used last, then by what they have left. Those that
// are out come last, the first one back before the rest.
acct_rows :: proc(b: Account_Badge) -> []Acct_Row {
	out := make([dynamic]Acct_Row, 0, 8, context.temp_allocator)
	now := diri_now_unix()
	before :: proc(p: Agent_Provider, x, y: Acct_Row) -> bool {
		if x.out != y.out do return y.out
		if x.out do return x.room.resets_at < y.room.resets_at
		if i, j := acct_rank(p, x.a.id), acct_rank(p, y.a.id); i != j do return i < j
		return x.room.known && y.room.known && x.room.left_pct > y.room.left_pct
	}
	for a in accounts_choices(&g_accounts_view.store, b.prov) {
		if accounts_same_login(a, b.a) do continue
		r := Acct_Row{a = a, room = account_room(a, now)}
		r.out = acct_out(r.room)
		at := len(out)
		for at > 0 && before(b.prov, r, out[at - 1]) do at -= 1
		inject_at(&out, at, r)
	}
	return out[:]
}

@(private = "file")
acct_next :: proc(rows: []Acct_Row) -> ^Account {
	return len(rows) > 0 && !rows[0].out ? rows[0].a : nil
}

// ── Switching ────────────────────────────────────────────────────────────────

// The next message uses `a`. A reply that is being written stays on the account it started with.
acct_take :: proc(app: ^App_State, b: Account_Badge, a: ^Account) {
	if a == nil || !b.on || len(b.host) > 0 || accounts_same_login(a, b.a) do return
	st := &g_accounts_view.store
	acct_used(b.prov, b.a.id)
	id := strings.clone(a.id, context.temp_allocator)
	if b.space >= 0 {
		space := space_id_str(b.space)
		x := space_account_find(st, b.prov, space)
		if x == nil do return
		own := b.own != nil ? b.own : b.a
		use, backup := strings.clone(x.use, context.temp_allocator), strings.clone(space_account_lasting(x), context.temp_allocator)
		now := diri_now_unix()
		back := own.limited_until
		// Its usage can say so before a chat has run into it.
		if r := account_room(own, now); acct_out(r) do back = max(back, r.resets_at > now ? r.resets_at : now + LIMIT_UNKNOWN_RETRY)
		if back > now {
			// Its own account is out and has its turn again at the reset: this is what it goes on with until
			// then. What the space does at other limits stays.
			accounts_client_space_set(&app.client, space, b.prov, use, id, back)
			return
		}
		if accounts_same_login(a, accounts_find(st, backup)) do backup = use // they change places
		accounts_client_space_set(&app.client, space, b.prov, id, backup)
		return
	}
	accounts_client_use(&app.client, id)
	if !daemon_client_connected(&app.client) do return
	replace_str(&st.active[b.prov], id) // shown at once; the daemon's echo confirms
	g_accounts_view.version += 1
}

acct_close :: proc() {
	g := &g_acct
	if g.cycle do acct_watch_keys(false)
	g.open, g.cycle, g.down = false, false, false
	g.in_at, g.out_at = -1, 0
}

// At once: something else opens in its place.
acct_shut :: proc() {
	acct_close()
	g_acct.sp, g_acct.r, g_acct.list_r = {}, {}, {}
}

@(private = "file")
acct_open :: proc() {
	g := &g_acct
	if g.open do return
	g.open, g.scroll, g.out_at, g.hot.n = true, 0, 0, 0
	when !ODIN_TEST do limits_request_refresh(every_account = true)
}

// The logo's part of the model button.
acct_mark_rect :: proc(chip: Rect) -> Rect {
	return Rect{chip.x, chip.y, COMPOSER_CHIP_LABEL_X + ACCT_LABEL_MORE - 2, chip.h}
}

@(private = "file")
acct_row_at :: proc(rows: []Acct_Row, x, y: f32) -> ^Account {
	g := &g_acct
	if !g.open || !rect_contains(g.list_r, x, y) do return nil
	for r, i in rows do if !r.out && rect_contains(acct_row_rect(i), x, y) do return r.a
	return nil
}

acct_row_rect :: proc(i: int) -> Rect {
	l := g_acct.list_r
	return Rect{l.x, l.y + l.h - f32(i + 1) * ACCT_ROW + g_acct.scroll, l.w, ACCT_ROW}
}

// A press on the logo. What it does waits for the release.
acct_press :: proc(app: ^App_State, chip: Rect, x, y: f32) -> bool {
	if !rect_contains(acct_mark_rect(chip), x, y) do return false
	b := acct_live(app)
	if !b.on || len(b.host) > 0 do return false
	g_acct.down = true
	return true
}

acct_release :: proc(app: ^App_State, x, y: f32) -> bool {
	g := &g_acct
	if !g.down do return false
	g.down = false
	b := acct_live(app)
	if !b.on do return true
	rows := acct_rows(b)
	if a := acct_row_at(rows, x, y); a != nil {
		acct_take(app, b, a)
		acct_close()
	} else if rect_contains(g.mark_r, x, y) {
		acct_take(app, b, acct_next(rows))
		acct_open() // and stays, to show it
		g.hot.n = 0
	} else if !rect_contains(g.r, x, y) do acct_close()
	return true
}

// On the logo while the model names are up (model_line.odin): they stay.
acct_press_in_picker :: proc(app: ^App_State, chip: Rect, x, y: f32) -> bool {
	if !acct_press(app, chip, x, y) do return false
	g_acct.down = false
	b := acct_live(app)
	acct_take(app, b, acct_next(acct_rows(b)))
	return true
}

// The list's own presses and its wheel (layers.odin).
acct_list_event :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_acct
	inside := rect_contains(g.r, ev.x, ev.y)
	if ev.kind == .Scroll {
		if inside do g.scroll += ev.dy
		return inside
	}
	if inside && ev.kind == .Mouse_Down do g.down = true
	if !inside && !rect_contains(g.mark_r, ev.x, ev.y) do acct_close()
	return inside
}

@(private = "file")
acct_step :: proc(rows: []Acct_Row, by: int) {
	g := &g_acct
	n := 0
	for r in rows do if !r.out do n += 1
	if n == 0 do return
	at := 0
	for r, i in rows[:n] do if r.a.id == aid(&g.hot) do at = i
	aid_set(&g.hot, rows[(at + by + n) % n].a.id)
	g.reveal = true
}

@(private = "file")
acct_commit :: proc(app: ^App_State) {
	b := acct_live(app)
	if b.on do for r in acct_rows(b) do if !r.out && r.a.id == aid(&g_acct.hot) {
		acct_take(app, b, r.a)
		break
	}
	acct_close()
}

// ⌘⇧A, and while it is held.
acct_key :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_acct
	if g.open && !g.cycle && ev.kind == .Text do acct_close() // writing goes on under it
	mine := ev.kind == .Key_Down && keys_resolve(&g_keys, ev, keys_app_ctx(app)) == .Account_Switch
	again := ev.phase & KEY_PHASE_REPEAT != 0
	if g.cycle {
		#partial switch ev.kind {
		case .Key_Up:
			if ev.phase & KEY_PHASE_MOD_RELEASE == 0 do return false
			acct_commit(app)
			return true
		case .Mouse_Move:
			if ev.mods & g.cycle_mods == 0 do acct_commit(app) // let go where the app didn't hear it
		case .Mouse_Down:
			acct_commit(app)
		case .Key_Down:
			b := acct_live(app)
			if !b.on {
				acct_close()
				return false
			}
			rows := acct_rows(b)
			#partial switch ev.key {
			case .Up:     acct_step(rows, 1)
			case .Down:   acct_step(rows, -1)
			case .Enter:  acct_commit(app)
			case .Escape: acct_close()
			case:
				if !mine {
					acct_commit(app)
					return false
				}
				if !again do acct_step(rows, 1)
			}
			return true
		}
		return false
	}
	if !mine || !layers_composer_on(app) do return false
	picking := behavior_is_open(&app.beh, ID_MODE_MENU) && !g_mln.side
	if app.beh.overlay_count > 0 && !picking do return false
	b := acct_live(app)
	if !b.on || len(b.host) > 0 do return false
	if again do return true
	rows := acct_rows(b)
	if picking {
		acct_take(app, b, acct_next(rows))
		return true
	}
	acct_shut()
	acct_open()
	g.cycle, g.cycle_mods = true, ev.mods & (MOD_CMD | MOD_CTRL)
	acct_watch_keys(true)
	if a := acct_next(rows); a != nil do aid_set(&g.hot, a.id)
	return true
}

// ── What it says ─────────────────────────────────────────────────────────────

@(private = "file")
acct_said :: proc(a: ^Account) -> string {return privacy_redact_text(a.name)}

@(private = "file")
acct_short :: proc(a: ^Account) -> string {
	return privacy_mode_active() ? acct_said(a) : account_short_name(&g_accounts_view.store, a)
}

@(private = "file")
acct_when :: proc(at: i64) -> string {
	buf := make([]u8, 32, context.temp_allocator)
	return limit_format_time(buf, at, diri_now_unix())
}

acct_room_text :: proc(loc: Locale, r: Account_Room) -> string {
	if !r.known do return ""
	if !acct_out(r) do return fmt.tprintf(tp_say(loc, "%d%% left", "queda %d%%", "剩余 %d%%", "残り %d%%", "%d%% 남음"), int(r.left_pct + 0.5))
	if r.resets_at <= 0 do return tp_say(loc, "at its limit", "en el límite", "已达上限", "上限に到達", "한도 도달")
	at := acct_when(r.resets_at)
	if strings.index_byte(at, ' ') >= 0 do return fmt.tprintf(tp_say(loc, "back %s", "vuelve %s", "%s 恢复", "%s に再開", "%s 재개"), at) // "Wed 15:40"
	return fmt.tprintf(tp_say(loc, "back at %s", "vuelve a las %s", "%s 恢复", "%s に再開", "%s 재개"), at)
}

@(private = "file")
acct_some_space_has_own :: proc(p: Agent_Provider) -> bool {
	for &x in g_accounts_view.store.space_assigns do if x.provider == p do return true
	return false
}

// Under the account: which chats a switch is for, or what is happening to it.
acct_note :: proc(loc: Locale, b: Account_Badge) -> string {
	if b.own != nil {
		back := acct_room_text(loc, {known = true, resets_at = b.until})
		return fmt.tprintf(tp_say(loc, "%s is %s", "%s %s", "%s %s", "%s は %s", "%s %s"), acct_short(b.own), back)
	}
	if b.busy do return tp_say(loc, "Changes with your next message", "Cambia con tu próximo mensaje", "从下一条消息起生效", "次のメッセージから切り替わります", "다음 메시지부터 바뀝니다")
	if b.space >= 0 do return fmt.tprintf(tp_say(loc, "For every chat in %s", "Para todos los chats de %s", "用于“%s”中的所有对话", "%s のすべてのチャット", "%s의 모든 채팅"), spaces_name(b.space))
	if spaces_on() && acct_some_space_has_own(b.prov) {
		return tp_say(loc, "For spaces without their own account", "Para los espacios sin cuenta propia", "用于没有单独账号的空间", "専用アカウントのないスペース", "전용 계정이 없는 스페이스")
	}
	return fmt.tprintf(tp_say(loc, "For every %s chat", "Para todos los chats de %s", "用于所有 %s 对话", "すべての %s チャット", "모든 %s 채팅"), LOGIN_RULES[b.prov].name)
}

// On the logo where the list doesn't open: a host's own choice, and with the model names up.
acct_tip :: proc(loc: Locale, b: Account_Badge) -> string {
	if len(b.host) > 0 do return fmt.tprintf(tp_say(loc, "%s on %s", "%s en %s", "%s，用于 %s", "%s（%s）", "%s (%s)"), acct_said(b.a), b.host)
	room := acct_room_text(loc, b.room)
	return len(room) > 0 ? fmt.tprintf("%s, %s", acct_said(b.a), room) : acct_said(b.a)
}

// ── A company's icon ─────────────────────────────────────────────────────────

@(private = "file")
Acct_Icon :: struct {
	domain: [96]u8,
	n:      int,
	path:   [320]u8,
	state:  Favicon_State,
	req:    i32,
	tries:  int,
	at:     f64,
	uv:     [4]f32,
}

@(private = "file")
g_acct_icons: [16]Acct_Icon

acct_icons_reset :: proc() {g_acct_icons = {}}

// Mail anyone can have: its icon says nothing about whose account it is.
@(private = "file", rodata)
ACCT_PERSONAL := [?]string{"gmail", "googlemail", "outlook", "hotmail", "live", "msn", "icloud", "me", "mac", "yahoo", "ymail", "aol", "proton", "protonmail", "pm", "fastmail", "hey", "gmx", "zoho", "tutanota", "qq", "163", "126", "naver", "daum"}

// The part that could have an icon of its own, in small letters; "" = none.
acct_domain :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	at := strings.last_index_byte(a.name, '@')
	if at <= 0 || len(a.name) - at - 1 > 90 do return ""
	domain := strings.to_lower(a.name[at + 1:], context.temp_allocator)
	dot := strings.index_byte(domain, '.')
	if dot <= 0 do return ""
	for p in ACCT_PERSONAL do if domain[:dot] == p do return ""
	for &b in s.accounts { // two of one company: the same icon twice would tell nothing
		if b.provider != a.provider || !b.has_login || accounts_same_login(a, &b) do continue
		if i := strings.last_index_byte(b.name, '@'); i > 0 && strings.equal_fold(b.name[i + 1:], domain) do return ""
	}
	return domain
}

@(private = "file")
acct_icon :: proc(domain: string, now: f64) -> (uv: [4]f32, ok: bool) {
	if len(domain) == 0 do return
	e: ^Acct_Icon
	for &x in g_acct_icons {
		if x.n > 0 && string(x.domain[:x.n]) != domain do continue
		e = &x
		break
	}
	if e == nil do return
	if e.n == 0 {
		e.n = copy(e.domain[:len(e.domain) - 1], domain)
		_ = fmt.bprintf(e.path[:len(e.path) - 1], "%s/favicons/account-%s.png", diri_data_dir(context.temp_allocator), domain)
	}
	#partial switch e.state {
	case .Ready:
		e.state = .Uploading // asked every time: a full atlas starts over and the icon moves
	case .Failed:
		return
	case .Unknown:
		if now < e.at do return
		e.req = diri_os_account_icon(cstring(raw_data(e.domain[:])), cstring(raw_data(e.path[:])), !ODIN_TEST)
		if e.req >= 0 do e.state = .Pending
		else {
			e.tries += 1
			e.at = now + 1
			if e.tries > FAVICON_MAX_RETRIES do e.state = .Failed
		}
		return
	case .Pending:
		switch diri_os_favicon_poll(e.req) {
		case 0:  return
		case 1:  e.state = .Uploading
		case:    e.state = .Failed
		}
	}
	if e.state != .Uploading do return
	w, h, u0, v0, u1, v1: f32
	switch diri_os_image_slot(cstring(raw_data(e.path[:])), &w, &h, &u0, &v0, &u1, &v1) {
	case 1:
		e.uv, e.state = {u0, v0, u1, v1}, .Ready
		return e.uv, true
	case -1:
		e.state = .Failed
	}
	return
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// White reads on each, and neighbours stay apart for colour-blind eyes.
@(private = "file", rodata)
ACCT_TONES := [?]u32{0xA8641A, 0x2C7F73, 0xA83F60, 0x4D6FB5, 0x6B7A2C, 0x8A5A3C}

@(private = "file")
acct_face :: proc(dl: ^Draw_List, a: ^Account, cx, cy, size: f32, th: ^Theme, gone := false) {
	s := &g_accounts_view.store
	r := Rect{cx - size * 0.5, cy - size * 0.5, size, size}
	grey := mix_rgb(th.text_muted, surface_color(th, 1), th.dark ? 0.55 : 0.35, 1)
	if !privacy_mode_active() do if uv, ok := acct_icon(acct_domain(s, a), g_app.elapsed_sec); ok {
		if gone do draw_rect(dl, r, grey, size * 0.5)
		draw_image_rect(dl, r, uv[0], uv[1], uv[2], uv[3], size * 0.5, th.dark ? Color{1, 1, 1, 0.26} : Color{0, 0, 0, 0.14}, th.dark ? 0.75 : 0.5, gone ? 0.35 : 1)
		return
	}
	at := 0
	for &b in s.accounts {
		if b.id == a.id do break
		if b.provider == a.provider && len(b.twin) == 0 do at += 1
	}
	draw_rect(dl, r, gone ? grey : rgba_hex(ACCT_TONES[at % len(ACCT_TONES)]), size * 0.5)
	c, _ := utf8.decode_rune_in_string(account_short_name(s, a))
	if c == utf8.RUNE_ERROR do return
	b, n := utf8.encode_rune(unicode.to_upper(c))
	letter := string(b[:n])
	pt := size * 0.64
	draw_text_centered_y(dl, letter, cx - measure_text(letter, pt, .Bold) * 0.5, r, pt, gone ? mix_rgb(grey, th.text, 0.62, 1) : Color{1, 1, 1, 1}, .Bold)
}

// The agent's logo with the badge at its lower right. `ground`: what the row stands on, which keeps the
// badge apart from the logo. Everything it can show stays left of the model's name.
acct_mark_draw :: proc(dl: ^Draw_List, b: Account_Badge, cx, cy: f32, ground: Color, th: ^Theme, pop: f32 = 1) {
	bx, by := cx + 7, cy + 5
	disc :: proc(dl: ^Draw_List, x, y, d: f32, c: Color) {draw_rect(dl, Rect{x - d * 0.5, y - d * 0.5, d, d}, c, d * 0.5)}
	if b.own != nil {
		disc(dl, cx + 10, cy - 6, 12, ground)
		acct_face(dl, b.own, cx + 10, cy - 6, 9, th, gone = true)
	}
	low := acct_low(b.room)
	disc(dl, bx, by, (low ? 18.5 : ACCT_FACE + 3) * min(pop, 1), ground)
	if !low {
		acct_face(dl, b.a, bx, by, ACCT_FACE * pop, th, acct_out(b.room))
		return
	}
	acct_face(dl, b.a, bx, by, 10 * pop, th)
	R :: f32(7.25)
	amber := skin_panel_tone(th, th.status_waiting)
	draw_rect(dl, Rect{bx - 8, by - 8, 16, 16}, {}, 8, th.border_strong, 1.5)
	n := max(2, int(math.ceil(b.room.left_pct / 100 * 40)))
	full := f32(b.room.left_pct / 100) * math.TAU
	for i in 0 ..< n {
		t0, t1 := full * f32(i) / f32(n) - math.PI * 0.5, full * f32(i + 1) / f32(n) - math.PI * 0.5
		draw_line_piece(dl, {bx + math.cos(t0) * R, by + math.sin(t0) * R}, {bx + math.cos(t1) * R, by + math.sin(t1) * R}, 1.8, 1.8, 0, 0, 0, amber)
	}
}

acct_ground :: proc(th: ^Theme) -> Color {
	bg := composer_blur_bg_rgb(th)
	return {bg[0], bg[1], bg[2], 1}
}

// The composer in use has drawn its model button at `chip`. Returns how far in the badge is.
acct_shown :: proc(chip: Rect, b: Account_Badge) -> f32 {
	g := &g_acct
	g.mark_drawn = acct_mark_rect(chip)
	if g.seen_key == b.key && g.seen.n > 0 && aid(&g.seen) != b.a.id { // taken here, or moved on by itself at a limit
		acct_used(b.prov, aid(&g.seen))
		still: bool
		when !ODIN_TEST do still = diri_os_reduce_motion()
		if !still do g.pop = {value = 0.3, target = 1}
	}
	g.seen_key = b.key
	aid_set(&g.seen, b.a.id)
	return g.pop.target > 0 ? g.pop.value : 1
}

// Every frame, over the composer: opens under a resting pointer, and draws the list.
acct_list_draw :: proc(dl: ^Draw_List, app: ^App_State, sheet: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	g := &g_acct
	g.mark_r, g.mark_drawn = g.mark_drawn, {}
	if g.pop.target > 0 {
		if spring_step(&g.pop, dt, 0.22, 0.2) do anim = true
		else do g.pop = {}
	}
	b := acct_live(app)
	if !b.on || len(b.host) > 0 || g.mark_r.w <= 0 {
		if g.open || g.sp.value > 0 do acct_shut()
		g.in_at = 0
		return
	}
	now := app.elapsed_sec
	on_mark := rect_contains(g.mark_r, mx, my)
	if !g.cycle {
		if on_mark || g.down || (g.open && rect_contains(g.r, mx, my)) {
			g.out_at = 0
			if !g.open && on_mark && g.in_at >= 0 && (!app.mouse_down || g.down) {
				if g.in_at == 0 do g.in_at = now
				if now - g.in_at >= ACCT_IN_S do acct_open()
				else do anim = true
			}
		} else {
			g.in_at = 0
			if g.open {
				if g.out_at == 0 do g.out_at = now
				if now - g.out_at >= ACCT_OUT_S do acct_close()
				else do anim = true
				g.in_at = 0
			}
		}
	}
	g.sp.target = g.open ? 1 : 0
	anim |= spring_step(&g.sp, dt, g.open ? 0.13 : 0.11)
	o := clamp(g.sp.value, 0, 1)
	if !g.open && o < 0.02 {
		g.sp, g.r, g.list_r = {}, {}, {}
		return
	}

	loc := app.locale
	rows := acct_rows(b)
	name, room, note := acct_said(b.a), acct_room_text(loc, b.room), acct_note(loc, b)
	room_w := len(room) > 0 ? measure_text(room, 13, .Tabular) + 16 : 0
	w := max(measure_text(name, 13, .Medium) + room_w, measure_text(note, 12.5)) + 2
	for r in rows do w = max(w, 27 + measure_text(acct_short(r.a), 13) + 16 + measure_text(acct_room_text(loc, r.room), 13, .Tabular) + 2)
	w = min(clamp(w + (ACCT_PAD + 8) * 2, ACCT_W_MIN, ACCT_W_MAX), sheet.w - 16)
	HEAD :: f32(50)
	foot := g.mark_r.y - 1 - skin_popover_rim(th)
	most := max(ACCT_ROW * 2, min(ACCT_LIST_MAX, foot - sheet.y - HEAD - 60))
	all_h := f32(len(rows)) * ACCT_ROW
	list_h := min(all_h, most)
	h := ACCT_PAD * 2 + HEAD + list_h
	card := Rect{clamp(g.mark_r.x - 8, sheet.x + 8, sheet.x + sheet.w - w - 8), foot - h + (1 - o) * 3, w, h}
	g.r = card
	g.list_r = Rect{card.x + ACCT_PAD, card.y + ACCT_PAD + HEAD, card.w - ACCT_PAD * 2, list_h}

	// Which one a click takes: the one under the pointer, and from the logo the one used last.
	moved := g.at != {mx, my}
	g.at = {mx, my}
	if a := acct_row_at(rows, mx, my); a != nil && moved do aid_set(&g.hot, a.id)
	hot := -1
	for r, i in rows do if !r.out && r.a.id == aid(&g.hot) do hot = i
	if (on_mark && !g.cycle) || hot < 0 {
		hot = acct_next(rows) != nil ? 0 : -1
		if hot == 0 do aid_set(&g.hot, rows[0].a.id)
	}
	if g.reveal && hot >= 0 do g.scroll = clamp(g.scroll, f32(hot + 1) * ACCT_ROW - list_h, f32(hot) * ACCT_ROW)
	g.reveal = false
	g.scroll = clamp(g.scroll, 0, max(0, all_h - list_h))

	glass := glass_enabled() && !glass_workspace_covered()
	tok: Glass_Token
	if glass {
		tok = glass_surface_begin(dl, GLASS_ID_ACCOUNTS, card, 13, alpha = o)
	} else if !skin_draw_popover_box(dl, card, th, 4, 13, o, 2) {
		draw_shadow(dl, card, 13, 22, 8, Color{0, 0, 0, (th.dark ? f32(0.46) : f32(0.12)) * o})
		bg, edge := surface_color(th, 4), th.border_strong
		bg[3] *= o
		edge[3] *= o
		draw_rect(dl, card, bg, 13, edge, 1)
	}
	q0 := dl.count
	x, in_w := card.x + ACCT_PAD + 8, card.w - (ACCT_PAD + 8) * 2
	warn := acct_low(b.room) || acct_out(b.room)
	hr := Rect{x, card.y + ACCT_PAD + 6, in_w, 18}
	draw_text_ellipsized(dl, name, x, hr, in_w - room_w, 13, th.text, .Medium)
	draw_text_right(dl, room, hr, 0, 13, warn ? skin_panel_tone(th, th.status_waiting) : th.text_muted, .Tabular)
	draw_text_ellipsized(dl, note, x, Rect{x, hr.y + 19, in_w, 17}, in_w, 12.5, th.text_muted)
	if all_h > list_h && !skin_draw_groove(dl, x, g.list_r.y - 1, in_w, th) do draw_rect(dl, Rect{x, g.list_r.y - 1, in_w, 1}, th.border)
	old := clip_push(dl, g.list_r)
	for r, i in rows {
		rr := acct_row_rect(i)
		if rr.y + rr.h < g.list_r.y || rr.y > g.list_r.y + g.list_r.h do continue
		lit := i == hot
		if lit && !skin_draw_menu_row(dl, rr, th, true, 8) do draw_rect(dl, rr, th.active_fill, 8)
		acct_face(dl, r.a, rr.x + 17, rr.y + rr.h * 0.5, 18, th, r.out)
		said := acct_room_text(loc, r.room)
		sw := len(said) > 0 ? measure_text(said, 13, .Tabular) + 12 : 0
		draw_text_ellipsized(dl, acct_short(r.a), rr.x + 35, rr, rr.w - 43 - sw, 13, r.out ? th.text_muted : skin_selection_fg(th, lit, th.text))
		draw_text_right(dl, said, rr, 8, 13, acct_low(r.room) && !lit ? skin_panel_tone(th, th.status_waiting) : skin_selection_sub_fg(th, lit, th.text_muted), .Tabular)
	}
	dl.clip = old
	mln_fade(dl, q0, o, 0)
	if glass do glass_surface_end(dl, tok)
	return
}

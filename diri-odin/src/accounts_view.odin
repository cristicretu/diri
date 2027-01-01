package diri

import "core:fmt"
import "core:strings"
import "core:time"

// Settings › Accounts, in the Hosts page's shape: one row per account, grouped by agent. The account
// in use carries a check and its live plan windows; a limited one says until when; one still
// waiting for its sign-in says so. "Use" switches every session of that agent (1.0's one-click
// switch); "Remove" sits on hover. The rotation switch appears once an agent has two accounts.

ACC_ROWS_MAX :: 16

Accounts_Page :: struct {
	count:     int,
	ids:       [ACC_ROWS_MAX][64]u8,
	id_len:    [ACC_ROWS_MAX]int,
	use_r:     [ACC_ROWS_MAX]Rect,
	remove_r:  [ACC_ROWS_MAX]Rect,
	add_r:     [4]Rect, // Claude, Codex, Gemini, Grok Build
	rotate_r:  Rect,
	drawn_at:  time.Tick,
	asked_at:  time.Tick,
	signin_r:  [ACC_ROWS_MAX]Rect, // "Sign in again" on an account from Diri 1.0 that has no login
}

g_accp: Accounts_Page

Acc_Str :: enum u8 {
	Title,
	Rotate,
	Tip_Rotate,
	Add_Claude,
	Add_Codex,
	Add_Gemini,
	Add_Grok,
	Claude,
	Codex,
	Gemini,
	Grok,
	In_Use,
	On_Hosts,
	Limited_Until,
	Not_Signed_In,
	Use,
	Remove,
	Sign_In_Again,
}

ACC_STRINGS := [Locale][Acc_Str]string{
	.EN = {
		.Title         = "Accounts",
		.Rotate        = "Switch accounts when one runs out",
		.Tip_Rotate    = "A session that hits its usage limit continues on the next account that has room",
		.Add_Claude    = "Add Claude Code account",
		.Add_Codex     = "Add Codex account",
		.Add_Gemini    = "Add Gemini account",
		.Add_Grok      = "Add Grok Build account",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Gemini        = "Gemini",
		.Grok          = "Grok Build",
		.In_Use        = "In use",
		.On_Hosts      = "On %s",
		.Limited_Until = "Limited until %s",
		.Not_Signed_In = "Not signed in",
		.Use           = "Use",
		.Remove        = "Remove",
		.Sign_In_Again = "Sign in again",
	},
	.ES = {
		.Title         = "Cuentas",
		.Rotate        = "Cambiar de cuenta al agotar una",
		.Tip_Rotate    = "Una sesión que llega a su límite de uso sigue en la siguiente cuenta con margen",
		.Add_Claude    = "Añadir cuenta de Claude Code",
		.Add_Codex     = "Añadir cuenta de Codex",
		.Add_Gemini    = "Añadir cuenta de Gemini",
		.Add_Grok      = "Añadir cuenta de Grok Build",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Gemini        = "Gemini",
		.Grok          = "Grok Build",
		.In_Use        = "En uso",
		.On_Hosts      = "En %s",
		.Limited_Until = "Limitada hasta las %s",
		.Not_Signed_In = "Sin iniciar sesión",
		.Use           = "Usar",
		.Remove        = "Quitar",
		.Sign_In_Again = "Volver a iniciar sesión",
	},
	.ZH = {
		.Title         = "账户",
		.Rotate        = "用完时切换账户",
		.Tip_Rotate    = "达到用量上限的会话会在下一个有余量的账户上继续",
		.Add_Claude    = "添加 Claude Code 账户",
		.Add_Codex     = "添加 Codex 账户",
		.Add_Gemini    = "添加 Gemini 账户",
		.Add_Grok      = "添加 Grok Build 账户",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Gemini        = "Gemini",
		.Grok          = "Grok Build",
		.In_Use        = "使用中",
		.On_Hosts      = "用于 %s",
		.Limited_Until = "受限至 %s",
		.Not_Signed_In = "未登录",
		.Use           = "使用",
		.Remove        = "移除",
		.Sign_In_Again = "重新登录",
	},
	.JA = {
		.Title         = "アカウント",
		.Rotate        = "上限に達したらアカウントを切り替える",
		.Tip_Rotate    = "使用上限に達したセッションは、余裕のある次のアカウントで続行されます",
		.Add_Claude    = "Claude Code アカウントを追加",
		.Add_Codex     = "Codex アカウントを追加",
		.Add_Gemini    = "Gemini アカウントを追加",
		.Add_Grok      = "Grok Build アカウントを追加",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Gemini        = "Gemini",
		.Grok          = "Grok Build",
		.In_Use        = "使用中",
		.On_Hosts      = "%s で使用",
		.Limited_Until = "%s まで制限中",
		.Not_Signed_In = "未サインイン",
		.Use           = "使用",
		.Remove        = "削除",
		.Sign_In_Again = "再サインイン",
	},
	.KO = {
		.Title         = "계정",
		.Rotate        = "한도 도달 시 계정 전환",
		.Tip_Rotate    = "사용량 한도에 도달한 세션은 여유가 있는 다음 계정으로 이어집니다",
		.Add_Claude    = "Claude Code 계정 추가",
		.Add_Codex     = "Codex 계정 추가",
		.Add_Gemini    = "Gemini 계정 추가",
		.Add_Grok      = "Grok Build 계정 추가",
		.Claude        = "Claude Code",
		.Codex         = "Codex",
		.Gemini        = "Gemini",
		.Grok          = "Grok Build",
		.In_Use        = "사용 중",
		.On_Hosts      = "%s에서 사용",
		.Limited_Until = "%s까지 제한됨",
		.Not_Signed_In = "로그인되지 않음",
		.Use           = "사용",
		.Remove        = "제거",
		.Sign_In_Again = "다시 로그인",
	},
}

atr :: proc(loc: Locale, id: Acc_Str) -> string {
	return ACC_STRINGS[loc][id]
}

// Live plan windows of the login in use, from the limits the app already reads (limits.odin).
@(private = "file")
acc_live_windows :: proc(a: ^Account, now: i64) -> string {
	pl: ^Provider_Limits
	#partial switch a.provider {
	case .Claude: pl = limits_claude(a.id)
	case .Codex:  pl = &g_limits.codex
	case .Gemini: pl = &g_limits.gemini
	case .Grok:   pl = &g_limits.grok
	case:         return ""
	}
	if pl == nil do return ""
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	for i in 0 ..< pl.count {
		w := &pl.windows[i]
		if !limit_window_live(w, now) || len(parts) >= 2 do continue
		buf := make([]u8, 48, context.temp_allocator)
		append(&parts, fmt.tprintf("%s %s", limit_window_label(w), limits_window_detail(buf, w, now)))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

// What the row says under the name: in use (and its windows), limited until, host assignment, or not signed in.
accounts_row_status :: proc(loc: Locale, s: ^Accounts_Store, a: ^Account, active: bool, now: i64) -> string {
	if !a.has_login do return atr(loc, .Not_Signed_In)
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	if a.limited_until > now {
		buf := make([]u8, 32, context.temp_allocator)
		append(&parts, fmt.tprintf(atr(loc, .Limited_Until), limit_format_time(buf, a.limited_until, now)))
	} else {
		if active do append(&parts, atr(loc, .In_Use))
		if active || a.provider == .Claude do if w := acc_live_windows(a, now); len(w) > 0 do append(&parts, w)
	}
	if of := spaces_of_account(s, a.id); len(of) > 0 do append(&parts, fmt.tprintf(atr(loc, .On_Hosts), of))
	if hosts := accounts_hosts_for_account(s, a.id); len(hosts) > 0 {
		append(&parts, fmt.tprintf(atr(loc, .On_Hosts), strings.join(hosts, ", ", context.temp_allocator)))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

accounts_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) -> (anim: bool) {
	loc := app.locale
	s := &g_accounts_view.store
	px := pane_r.x + 28
	pw := max(260.0, pane_r.w - 56)
	now := diri_now_unix()
	accounts_page_refresh(app)
	if len(g_accounts_view.pending_signin) > 0 do accounts_open_signin(app)

	y := pane_r.y + 62
	g_accp.rotate_r = {}
	if accounts_count(s, .Claude) >= 2 || accounts_count(s, .Codex) >= 2 || accounts_count(s, .Gemini) >= 2 || accounts_count(s, .Grok) >= 2 {
		rt := atr(loc, .Rotate)
		t_r := Rect{px, y + 5, min(pw - 60, measure_text(rt, 13.5, .Regular) + 4), 20}
		draw_text_ellipsized(dl, rt, px, t_r, pw - 60, 13.5, th.text, .Regular)
		tip(t_r, atr(loc, .Tip_Rotate), "", 9200, !is_top)
		sr := Rect{px + pw - skin_switch_w(), y + 5, skin_switch_w(), 20}
		draw_settings_switch(dl, sr, s.rotate, is_top && rect_contains(sr, mx, my), th)
		g_accp.rotate_r = sr
		y += 30
		draw_rect(dl, Rect{px, y + 4, pw, 1}, th.border)
		y += 18
	}

	g_accp.count = 0
	for p in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		if accounts_count(s, p) == 0 do continue
		p_lbl: Acc_Str = .Claude
		if p == .Codex do p_lbl = .Codex
		else if p == .Gemini do p_lbl = .Gemini
		else if p == .Grok do p_lbl = .Grok
		draw_text_ellipsized(dl, atr(loc, p_lbl), px, Rect{px, y, pw, 20}, pw, 12.0, th.text_muted, .Regular)
		y += 24
		for &a in s.accounts {
			if a.provider != p || g_accp.count >= ACC_ROWS_MAX do continue
			i := g_accp.count
			g_accp.count += 1
			g_accp.id_len[i] = copy(g_accp.ids[i][:], a.id)
			active := s.active[p] == a.id
			status := accounts_row_status(loc, s, &a, active, now)
			row_h: f32 = len(status) > 0 ? 50 : 36
			rr := Rect{px, y, pw, row_h}
			hov := is_top && rect_contains(rr, mx, my)
			if hov do draw_rect(dl, rr, th.hover_fill, 10.0)
			name_r := Rect{rr.x + 34, rr.y + 8, rr.w - 34 - 150, 20}
			if active do draw_ui_icon(dl, .Check, rr.x + 16, name_r.y + 10, 12.5, th.text)
			draw_text_ellipsized(dl, a.name, name_r.x, name_r, name_r.w, 13.0, th.text, .Regular)
			if len(status) > 0 {
				col := a.limited_until > now || !a.has_login ? th.text_secondary : th.text_muted
				draw_text_ellipsized(dl, status, name_r.x, Rect{name_r.x, name_r.y + 21, rr.w - 50, 18}, rr.w - 50, 12.0, col, .Regular)
			}
			g_accp.use_r[i] = {}
			g_accp.remove_r[i] = {}
			g_accp.signin_r[i] = {}
			bx := rr.x + rr.w - 8
			if !a.has_login && len(a.diri1_id) > 0 {
				sl := atr(loc, .Sign_In_Again)
				sw := measure_text(sl, 12.0, .Regular) + 20
				sr := Rect{bx - sw, rr.y + 6, sw, 24}
				draw_ff_button(dl, sr, sl, .Ghost, th, .Compact, is_top && rect_contains(sr, mx, my), false, false)
				g_accp.signin_r[i] = sr
				bx = sr.x - 4
			}
			if !active && a.has_login {
				ul := atr(loc, .Use)
				uw := measure_text(ul, 12.0, .Regular) + 20
				ur := Rect{bx - uw, rr.y + 6, uw, 24}
				draw_ff_button(dl, ur, ul, .Ghost, th, .Compact, is_top && rect_contains(ur, mx, my), false, false)
				g_accp.use_r[i] = ur
				bx = ur.x - 4
			}
			if hov && !a.builtin {
				rl := atr(loc, .Remove)
				rw := measure_text(rl, 12.0, .Regular) + 20
				xr := Rect{bx - rw, rr.y + 6, rw, 24}
				xh := rect_contains(xr, mx, my)
				if xh do draw_rect(dl, xr, th.active_fill, 7.0)
				draw_text_centered_y(dl, rl, xr.x + 10, xr, 12.0, xh ? th.text : th.text_muted, .Regular)
				g_accp.remove_r[i] = xr
			}
			y += row_h + 2
		}
		y += 14
	}

	// One add button per agent, wrapping cleanly if the pane is narrow.
	add_ids := [4]Acc_Str{.Add_Claude, .Add_Codex, .Add_Gemini, .Add_Grok}
	bx := px
	for k in 0 ..< 4 {
		lbl := atr(loc, add_ids[k])
		bw := measure_text(lbl, 12.5, .Regular) + 28
		if bx > px && bx + bw > px + pw {
			bx = px
			y += 38
		}
		br := Rect{bx, y, bw, 30}
		draw_ff_button(dl, br, lbl, .Outline, th, .Compact, is_top && rect_contains(br, mx, my), false, false)
		g_accp.add_r[k] = br
		bx += br.w + 8
	}
	return
}

// Asks the daemon to re-read logins when the page opens, and every few seconds while an account
// still waits for its sign-in.
accounts_page_refresh :: proc(app: ^App_State) {
	now := time.tick_now()
	reopened := g_accp.drawn_at == {} || time.duration_seconds(time.tick_diff(g_accp.drawn_at, now)) > 1.5
	g_accp.drawn_at = now
	waiting := false
	for &a in g_accounts_view.store.accounts do if !a.has_login do waiting = true
	since := time.duration_seconds(time.tick_diff(g_accp.asked_at, now))
	if reopened || (waiting && since >= 3.0) {
		accounts_client_refresh(&app.client)
		if reopened do limits_request_refresh(every_account = true)
		g_accp.asked_at = now
		since = 0
	}
	if waiting do diri_os_request_render_after((3.0 - since) * 1000 + 50)
}

// The sign-in runs in a terminal tab, where the agent's own login flow can open the browser.
accounts_open_signin :: proc(app: ^App_State) {
	cmd := strings.clone(g_accounts_view.pending_signin, context.temp_allocator)
	replace_str(&g_accounts_view.pending_signin, "")
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	idx := create_terminal_session(app, -1, .Shell)
	if idx < 0 do return
	if ts := ensure_terminal_spawned(app, idx); ts != nil do term_write_str(ts, strings.concatenate({cmd, "\r"}, context.temp_allocator))
}

accounts_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	s := &g_accounts_view.store
	if g_accp.rotate_r.w > 0 && rect_contains(g_accp.rotate_r, x, y) {
		s.rotate = !s.rotate // shown at once; the daemon's echo confirms
		accounts_client_rotate(&app.client, s.rotate)
		return true
	}
	add_provs := [4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}
	for k in 0 ..< 4 {
		if rect_contains(g_accp.add_r[k], x, y) {
			accounts_client_add(&app.client, add_provs[k])
			return true
		}
	}
	for i in 0 ..< g_accp.count {
		id := string(g_accp.ids[i][:g_accp.id_len[i]])
		if g_accp.use_r[i].w > 0 && rect_contains(g_accp.use_r[i], x, y) {
			accounts_client_use(&app.client, id)
			return true
		}
		if g_accp.signin_r[i].w > 0 && rect_contains(g_accp.signin_r[i], x, y) {
			accounts_client_signin(&app.client, id)
			return true
		}
		if g_accp.remove_r[i].w > 0 && rect_contains(g_accp.remove_r[i], x, y) {
			accounts_client_remove(&app.client, id)
			return true
		}
	}
	return false
}

// Settings rail glyph: a head and shoulders, in the rail's stroke weight.
draw_account_icon :: proc(dl: ^Draw_List, cx, cy: f32, c: Color) {
	clear_c := Color{0, 0, 0, 0}
	draw_rect(dl, Rect{cx - 2.6, cy - 6.0, 5.2, 5.2}, clear_c, 2.6, c, 1.3)
	old := clip_push(dl, Rect{cx - 7, cy - 1, 14, 6.6})
	draw_rect(dl, Rect{cx - 5.2, cy + 0.6, 10.4, 10}, clear_c, 5.0, c, 1.3)
	dl.clip = old
}

package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

// Settings › General › Worktree cleanup (its own view): the rules (for all projects, or one), then each worktree
// Diri made with why it is kept, then the latest removals. The daemon owns all of it
// (worktree_cleanup_daemon.odin); the page asks for the state when it opens.

@(private = "file")
Wtc_View_Item :: struct {
	path, project, reason: string,
}

@(private = "file")
Wtc_Menu :: enum u8 {None, Scope, Days, Keep}

WTC_VIEW_ROWS :: 12
WTC_VIEW_REMOVED :: 5
@(private = "file")
WTC_MENU_MAX :: 16

@(private = "file")
Wtc_View :: struct {
	known:    bool,
	on:       bool,
	config:   Wtc_Config,
	items:    [dynamic]Wtc_View_Item,
	removed:  [dynamic]Wtc_View_Item,
	scope:    string, // project folder the rules shown are for; "" = all projects
	drawn_at: time.Tick,
	menu:     Wtc_Menu,
	// hit rects of the last frame
	scope_r, merge_r, close_r, days_r, unchanged_r, keep_r, reset_r: Rect,
	menu_r:   Rect,
	opt_r:    [WTC_MENU_MAX]Rect,
	opt_n:    int,
}

@(private = "file")
g_wtc_view: Wtc_View

@(private = "file")
wtc_view_items_free :: proc(list: ^[dynamic]Wtc_View_Item) {
	for it in list {
		delete(it.path)
		delete(it.project)
		delete(it.reason)
	}
	clear(list)
}

@(private = "file")
wtc_view_items_take :: proc(list: ^[dynamic]Wtc_View_Item, arr: json.Array) {
	wtc_view_items_free(list)
	for item in arr {
		o := item.(json.Object) or_continue
		append(list, Wtc_View_Item{
			path = strings.clone(json_obj_str(o, "path", "")),
			project = strings.clone(json_obj_str(o, "project", "")),
			reason = strings.clone(json_obj_str(o, "reason", "")),
		})
	}
}

// {"ev":"wtc_state"} from the daemon (client.odin).
wtc_client_apply :: proc(obj: json.Object) -> bool {
	v := &g_wtc_view
	v.known = true
	v.on = json_obj_bool(obj, "on", false)
	wtc_config_destroy(&v.config)
	v.config.rules = WTC_DEFAULT_RULES
	if co, ok := obj["config"].(json.Object); ok do wtc_config_from_json(co, &v.config)
	items, _ := obj["items"].(json.Array)
	wtc_view_items_take(&v.items, items)
	removed, _ := obj["removed"].(json.Array)
	wtc_view_items_take(&v.removed, removed)
	return true
}

@(private = "file")
wtc_base :: proc(p: string) -> string {
	k := wtc_path_key(p)
	if i := strings.last_index_byte(k, '/'); i >= 0 do return k[i + 1:]
	return k
}

@(private = "file")
wtc_project_name :: proc(app: ^App_State, path: string) -> string {
	key := wtc_path_key(path)
	for &g in app.client.state.groups do if wtc_path_key(g.path) == key && len(g.name) > 0 do return g.name
	return wtc_base(path)
}

@(private = "file")
wtc_days_label :: proc(n: int) -> string {
	return n <= 0 ? "Off" : fmt.tprintf("%d days", n)
}

@(private = "file")
wtc_keep_label :: proc(k: Wtc_Keep_When) -> string {
	switch k {
	case .Uncommitted:     return "Uncommitted changes"
	case .Any_Local_Files: return "Any local files"
	case .Tracked_Only:    return "Changes to tracked files"
	}
	return ""
}

@(private = "file")
wtc_send_rules :: proc(app: ^App_State, r: Wtc_Rules) {
	v := &g_wtc_view
	wtc_config_set(&v.config, v.scope, r) // shown at once; the daemon's answer confirms
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"wtc_set","project":`)
	json_write_str(&sb, v.scope)
	strings.write_string(&sb, `,"rules":`)
	wtc_rules_write(&sb, r)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// Options of the open menu: labels, and which is current.
@(private = "file")
wtc_menu_options :: proc(app: ^App_State, out: ^[WTC_MENU_MAX]string) -> (n: int, cur: int) {
	v := &g_wtc_view
	r, _ := wtc_rules_for(&v.config, v.scope)
	cur = -1
	switch v.menu {
	case .None:
	case .Scope:
		out[0] = "All projects"
		n = 1
		if len(v.scope) == 0 do cur = 0
		for &g in app.client.state.groups {
			if n >= WTC_MENU_MAX do break
			if len(wtc_path_key(g.path)) == 0 do continue
			if wtc_path_key(g.path) == v.scope do cur = n
			out[n] = len(g.name) > 0 ? g.name : wtc_base(g.path)
			n += 1
		}
	case .Days:
		for d, i in WTC_DAY_CHOICES {
			out[i] = wtc_days_label(d)
			if d == r.after_days do cur = i
		}
		n = len(WTC_DAY_CHOICES)
	case .Keep:
		for k in Wtc_Keep_When {
			out[n] = wtc_keep_label(k)
			if k == r.keep_when do cur = n
			n += 1
		}
	}
	return
}

@(private = "file")
wtc_menu_pick :: proc(app: ^App_State, i: int) {
	v := &g_wtc_view
	r, _ := wtc_rules_for(&v.config, v.scope)
	switch v.menu {
	case .None:
	case .Scope:
		if len(v.scope) > 0 do delete(v.scope)
		v.scope = ""
		k := 1
		for &g in app.client.state.groups {
			if len(wtc_path_key(g.path)) == 0 do continue
			if k == i {
				v.scope = strings.clone(wtc_path_key(g.path))
				break
			}
			k += 1
		}
	case .Days:
		days := WTC_DAY_CHOICES
		if i >= 0 && i < len(days) {
			r.after_days = days[i]
			wtc_send_rules(app, r)
		}
	case .Keep:
		if i >= 0 && i < len(Wtc_Keep_When) {
			r.keep_when = Wtc_Keep_When(i)
			wtc_send_rules(app, r)
		}
	}
}

// Once a frame while General or its Worktree cleanup view is drawn: asks the daemon for the
// state when the page opens. True when there is a cleanup to show.
wtc_settings_poll :: proc(app: ^App_State) -> bool {
	v := &g_wtc_view
	now := time.tick_now()
	if v.drawn_at == {} || time.duration_seconds(time.tick_diff(v.drawn_at, now)) > 1.5 { // the page opened
		v.menu = .None
		if daemon_client_connected(&app.client) do _ = daemon_client_write_line(&app.client, `{"op":"wtc_get"}`)
	}
	v.drawn_at = now
	return v.known && v.on
}

// Settings › General › Worktree cleanup, from `y` (the top of the view). Nothing before the
// daemon answered. Returns where the view ends.
wtc_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, pw: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end: f32) {
	v := &g_wtc_view
	shown := wtc_settings_poll(app)
	v.scope_r, v.merge_r, v.close_r, v.days_r, v.unchanged_r, v.keep_r, v.reset_r, v.menu_r = {}, {}, {}, {}, {}, {}, {}, {}
	v.opt_n = 0
	if !shown do return y
	hot :: proc(r: Rect, mx, my: f32, live: bool) -> bool {return live && rect_contains(r, mx, my)}
	live_rows := live && v.menu == .None
	pitch := SETTINGS_GENERAL_PITCH
	sel_w := min(f32(210), pw * 0.45)

	cy := y
	if len(app.client.state.groups) > 0 { // which project the rules below are for
		title := "Rules for"
		draw_text_ellipsized(dl, title, px, Rect{px, cy + 7, pw - sel_w - 16, 20}, pw - sel_w - 16, 13.5, th.text, .Regular)
		v.scope_r = Rect{px + pw - sel_w, cy, sel_w, 34}
		scope_lbl := len(v.scope) > 0 ? wtc_project_name(app, v.scope) : "All projects"
		draw_ff_select_trigger(dl, v.scope_r, scope_lbl, v.menu == .Scope, hot(v.scope_r, mx, my, live_rows), false, th)
		draw_rect(dl, Rect{px, cy + 34 + SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		cy += pitch
	}
	r, own := wtc_rules_for(&v.config, v.scope)

	Row :: struct {label, tip_s: string, rect: ^Rect, on: bool, is_switch: bool, value: string, menu: Wtc_Menu}
	rows := [5]Row{
		{"Remove after its pull request merges", "", &v.merge_r, r.on_merge, true, "", .None},
		{"Remove when its session closes", "", &v.close_r, r.on_close, true, "", .None},
		{"Remove after no activity for", "", &v.days_r, false, false, wtc_days_label(r.after_days), .Days},
		{"Remove if it never changed", "Once its session has closed or been idle for a day", &v.unchanged_r, r.unchanged, true, "", .None},
		{"Keep it while it has", "", &v.keep_r, false, false, wtc_keep_label(r.keep_when), .Keep},
	}
	for row, i in rows {
		lr := Rect{px, cy + 7, min(pw - sel_w - 16, measure_text(row.label, 13.5, .Regular) + 4), 20}
		draw_text_ellipsized(dl, row.label, px, lr, pw - sel_w - 16, 13.5, th.text, .Regular)
		if len(row.tip_s) > 0 do tip(lr, row.tip_s, "", 9401 + i, !live_rows)
		if row.is_switch {
			row.rect^ = Rect{px + pw - skin_switch_w(), cy + 7, skin_switch_w(), 20}
			draw_settings_switch(dl, row.rect^, row.on, hot(row.rect^, mx, my, live_rows), th)
		} else {
			row.rect^ = Rect{px + pw - sel_w, cy, sel_w, 34}
			draw_ff_select_trigger(dl, row.rect^, row.value, v.menu == row.menu, hot(row.rect^, mx, my, live_rows), false, th)
		}
		if i < len(rows) - 1 do draw_rect(dl, Rect{px, cy + 34 + SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		cy += pitch
	}
	if own {
		lbl := "Use the rules for all projects"
		v.reset_r = Rect{px, cy, measure_text(lbl, 12.5, .Regular) + 28, 30}
		draw_ff_button(dl, v.reset_r, lbl, .Outline, th, .Compact, hot(v.reset_r, mx, my, live_rows), false, false)
		cy += 44
	}

	list :: proc(dl: ^Draw_List, app: ^App_State, head: string, items: []Wtc_View_Item, cap_n: int, px, y, pw: f32, th: ^Theme) -> f32 {
		if len(items) == 0 do return y
		cy := y + 6
		draw_text_ellipsized(dl, head, px, Rect{px, cy, pw, 18}, pw, 12.0, th.text_muted, .Regular)
		cy += 26
		for it, i in items {
			if i >= cap_n {
				draw_text_ellipsized(dl, fmt.tprintf("%d more", len(items) - i), px, Rect{px, cy, pw, 24}, pw, 12.0, th.text_muted, .Regular)
				cy += 24
				break
			}
			row := Rect{px, cy, pw, 26}
			name := wtc_base(it.path) // Diri names them <repository>-<tag>
			name_w := min(pw * 0.5, measure_text(name, 13.0, .Regular) + 4)
			draw_text_ellipsized(dl, name, px, row, name_w, 13.0, th.text_secondary, .Regular)
			draw_text_right(dl, it.reason, Rect{px + name_w + 16, cy, pw - name_w - 16, 26}, 0, 12.5, th.text_muted, .Regular)
			cy += 26
		}
		return cy
	}
	cy = list(dl, app, "Worktrees", v.items[:], WTC_VIEW_ROWS, px, cy, pw, th)
	cy = list(dl, app, "Removed", v.removed[:], WTC_VIEW_REMOVED, px, cy + (len(v.items) > 0 ? 8 : 0), pw, th)

	// The open menu, over the rows under its trigger (above it when there's no room below).
	if v.menu != .None {
		opts: [WTC_MENU_MAX]string
		n, cur := wtc_menu_options(app, &opts)
		anchor := v.scope_r
		#partial switch v.menu {
		case .Days: anchor = v.days_r
		case .Keep: anchor = v.keep_r
		}
		h := f32(n) * 30 + 12
		my_y := anchor.y + anchor.h + 4
		if my_y + h > vp.y + vp.h && anchor.y - 4 - h >= vp.y do my_y = anchor.y - 4 - h
		v.menu_r = Rect{anchor.x, my_y, anchor.w, h}
		draw_surface(dl, v.menu_r, 4, 12.0, th, 2)
		for i in 0 ..< n {
			ir := Rect{v.menu_r.x + 6, v.menu_r.y + 6 + f32(i) * 30, v.menu_r.w - 12, 28}
			h_on := live && rect_contains(ir, mx, my)
			if h_on do draw_rect(dl, ir, th.hover_fill, 8.0)
			draw_text_ellipsized(dl, opts[i], ir.x + 10, ir, max(0, ir.w - 34), 12.5, (h_on || i == cur) ? th.text : th.text_secondary, .Regular)
			if i == cur do draw_text_right(dl, "✓", ir, 10, 12.0, th.text_secondary, .Regular)
			v.opt_r[i] = ir
		}
		v.opt_n = n
	}
	return cy
}

wtc_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	v := &g_wtc_view
	if v.menu != .None { // a click anywhere closes the menu; on an option it also picks it
		for i in 0 ..< v.opt_n do if rect_contains(v.opt_r[i], x, y) {
			wtc_menu_pick(app, i)
			break
		}
		v.menu = .None
		return true
	}
	r, _ := wtc_rules_for(&v.config, v.scope)
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	switch {
	case hit(v.scope_r, x, y):
		v.menu = .Scope
	case hit(v.days_r, x, y):
		v.menu = .Days
	case hit(v.keep_r, x, y):
		v.menu = .Keep
	case hit(v.merge_r, x, y):
		r.on_merge = !r.on_merge
		wtc_send_rules(app, r)
	case hit(v.close_r, x, y):
		r.on_close = !r.on_close
		wtc_send_rules(app, r)
	case hit(v.unchanged_r, x, y):
		r.unchanged = !r.unchanged
		wtc_send_rules(app, r)
	case hit(v.reset_r, x, y):
		wtc_config_reset(&v.config, v.scope)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"wtc_set","reset":true,"project":`)
		json_write_str(&sb, v.scope)
		strings.write_byte(&sb, '}')
		_ = daemon_client_write_line(&app.client, strings.to_string(sb))
	case:
		return false
	}
	return true
}

// Esc closes an open menu first (main.odin).
wtc_settings_escape :: proc() -> bool {
	if g_wtc_view.menu == .None do return false
	g_wtc_view.menu = .None
	return true
}

wtc_view_keep_rect :: proc() -> Rect {return g_wtc_view.keep_r}

// Render fixtures (welcome_render.odin): the section as a person with a few worktrees sees it.
wtc_view_fixture :: proc(ev: string) {
	v, err := json.parse(transmute([]u8)ev, allocator = context.temp_allocator)
	if err != .None do return
	if o, ok := v.(json.Object); ok do _ = wtc_client_apply(o)
}

WTC_RENDER_FIXTURE :: `{"ev":"wtc_state","on":true,"swept_at":0,"config":{"version":1,"rules":{"on_merge":true,"on_close":false,"unchanged":false,"after_days":0,"keep_when":"uncommitted"},"projects":[]},` +
	`"items":[` +
	`{"path":"/Users/sam/.diri-odin/worktrees/atlas-3f2a1-4","project":"/Users/sam/code/atlas","reason":"its agent is working"},` +
	`{"path":"/Users/sam/.diri-odin/worktrees/atlas-3e9c0-2","project":"/Users/sam/code/atlas","reason":"uncommitted changes (4 files)"},` +
	`{"path":"/Users/sam/.diri-odin/worktrees/atlas-3d114-1","project":"/Users/sam/code/atlas","reason":"a terminal or program is open in it"},` +
	`{"path":"/Users/sam/.diri-odin/worktrees/web-3c870-3","project":"/Users/sam/code/web","reason":"its pull request hasn't merged"},` +
	`{"path":"/Users/sam/.diri-odin/worktrees/web-3b01f-1","project":"/Users/sam/code/web","reason":"2 commits aren't on a remote or another branch"}],` +
	`"removed":[` +
	`{"path":"/Users/sam/.diri-odin/worktrees/atlas-3a771-2","project":"/Users/sam/code/atlas","reason":"pull request #212 merged"},` +
	`{"path":"/Users/sam/.diri-odin/worktrees/web-39f00-5","project":"/Users/sam/code/web","reason":"pull request #208 merged"}]}`

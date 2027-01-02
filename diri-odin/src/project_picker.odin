package diri

import "core:math"
import "core:os"
import "core:strings"

// ── New chat: the project menu, with a filter ───────────────────────────────
// The pill above the new-chat headline opens this menu. Its field has focus at once. Empty, the menu
// lists "No project", the projects, and a few repositories found on this Mac; typing searches those
// and every folder ⌘P knows, with ⌘P's own matcher and ranking (folder_search). "Choose folder..."
// stays under the list whatever is typed. The field is the menu's own, so the composer's text is
// never touched.
//
// Rows are the overlay's roving items; the last one, after the rows, is "Choose folder...".
//
// While the new chat runs on a host, the rows are that host's folders (project_picker_host.odin).

ID_PROJECT_FILTER :: Widget_Id(188)

PP_W :: f32(340)
PP_ROW_H :: f32(30)
PP_HEAD_H :: f32(45) // the field and the line under it
PP_FOOT_H :: f32(45) // the line over "Choose folder..." and that row
PP_LIST_ROWS :: f32(9)
PP_PAD :: f32(6)

Pp_Row :: struct {
	entry:  int, // into entries, or -1
	result: int, // into results, when entry is -1
	hl:     Folder_Hl,
}

Project_Picker :: struct {
	field:         Text_Field,
	host:          int, // i+1 = the folders of hosts[i], 0 = this Mac's
	trigger:       Rect,
	vw, vh:        f32,
	entries:       [MAX_PROJECT_TARGETS]Project_Target_Entry, // text borrowed from the app, refreshed by every sync
	space_label: [112]u8,
	entry_count:   int, // without "Choose folder..."
	results:       [FOLDER_MAX_RESULTS]Folder_Result,
	rows:          [MAX_PROJECT_TARGETS + FOLDER_MAX_RESULTS]Pp_Row,
	row_count:     int,
	q_buf:         [256]u8,
	q_len:         int,
	key:           u64, // what rows were built from
	scroll:        f32,
	cands:         [dynamic]u32, // narrowed index candidates when extending the query
	matched:       [dynamic]u32, // matching index entries from the last build
	cache_gen:     u64,
	cache_valid:   bool,
	synced_gen:    u64,
	synced_groups: int,
	open_seq:      u64,
	recent_key:    u64,
	recent_ok:     [FOLDER_MAX_RECENTS]bool,
	recent_count:  int,
}

g_pp: Project_Picker

pp_is_open :: proc(app: ^App_State) -> bool {
	return behavior_is_open(&app.beh, ID_PROJECT_TARGET_MENU)
}

pp_open :: proc(app: ^App_State, trigger: Rect, vw, vh: f32) {
	if pp_is_open(app) do return
	folder_palette_ensure_ready()
	field_clear(&g_pp.field)
	g_pp.key = 0
	g_pp.q_len = 0
	g_pp.row_count = 0
	g_pp.scroll = 0
	g_pp.cache_valid = false
	g_pp.open_seq += 1
	clear(&g_pp.cands)
	clear(&g_pp.matched)
	g_pp.trigger, g_pp.vw, g_pp.vh = trigger, vw, vh
	_, for_schedule := sched_ed_project_group()
	g_pp.host = for_schedule ? 0 : ckm_host() + 1
	if g_pp.host > 0 do pph_opened()
	pp_build(app)
	cur := 0
	if g_pp.host > 0 {
		cur = pph_default(app)
		g_pph.placed = cur
	} else {
		for i in 0 ..< g_pp.row_count do if pp_row_is_current(app, g_pp.rows[i]) do cur = i
	}
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_PROJECT_TARGET_MENU, kind = .Dropdown,
		bounds = pp_popup_rect(), trigger_bounds = trigger,
		initial_focus_id = ID_PROJECT_FILTER, restore_focus_id = ID_COMPOSER_INPUT,
		roving_count = i32(g_pp.row_count + 1), roving_index = i32(cur),
	}) {
		trigger_overlay_entrance(app)
	}
	pp_follow(cur)
}

// Once a frame while the menu is open, before events.
pp_frame :: proc(app: ^App_State, trigger: Rect, vw, vh: f32) {
	if !pp_is_open(app) {
		g_pp.vw, g_pp.vh = vw, vh
		return
	}
	g_pp.trigger, g_pp.vw, g_pp.vh = trigger, vw, vh
	if r, ok := sched_ed_project_trigger(app); ok do g_pp.trigger = r // the schedule editor's (sched_editor.odin)
	pp_sync(app)
}

// Brings the rows up to date with the field, the projects and the folder index. Cheap when nothing
// changed; runs before anything reads a row, so keys typed within one frame act on what they filter.
pp_sync :: proc(app: ^App_State) {
	if !pp_is_open(app) do return
	if g_pp.host > 0 {
		pph_sync(app)
		return
	}
	top, _ := behavior_top_overlay(&app.beh)
	sel := int(top.roving_index)
	// The highlighted row, by what it is: rows can move when a project or the index arrives.
	sel_buf: [512]u8
	sel_path := ""
	sel_kind := Project_Target_Kind.Choose_Folder
	if sel >= 0 && sel < g_pp.row_count {
		sel_kind = pp_row_kind(g_pp.rows[sel])
		if e := g_pp.rows[sel].entry; e < 0 {
			n := copy(sel_buf[:], folder_result_path(&g_pp.results[g_pp.rows[sel].result]))
			sel_path = string(sel_buf[:n])
		}
	}
	typed := string(g_pp.q_buf[:g_pp.q_len]) != pp_query()
	if !pp_build(app) do return
	want := 0
	if !typed {
		want = min(sel, g_pp.row_count)
		if sel_kind == .Choose_Folder do want = g_pp.row_count
		else if len(sel_path) > 0 {
			for i in 0 ..< g_pp.row_count do if pp_row_path(g_pp.rows[i]) == sel_path do want = i
		}
	} else {
		g_pp.scroll = 0
	}
	behavior_set_roving_count(&app.beh, ID_PROJECT_TARGET_MENU, i32(g_pp.row_count + 1))
	behavior_set_roving_index(&app.beh, ID_PROJECT_TARGET_MENU, i32(want))
	behavior_set_overlay_bounds(&app.beh, ID_PROJECT_TARGET_MENU, pp_popup_rect())
	pp_follow(want)
}

@(private = "file")
pp_query :: proc() -> string {
	q := field_str(&g_pp.field)
	return q[:min(len(q), len(g_pp.q_buf))]
}

@(private = "file")
pp_hash :: proc(h: ^u64, s: string) {
	for b in transmute([]u8)s do h^ = (h^ ~ u64(b)) * 1099511628211
	h^ = (h^ ~ 0xFF) * 1099511628211
}

// True when the rows were rebuilt.
@(private = "file")
pp_build :: proc(app: ^App_State) -> bool {
	p := &g_pp
	if p.host > 0 do return pph_build(app)
	p.entry_count = build_project_target_entries(app, &p.entries) - 1
	if _, schedule := sched_ed_project_group(); !schedule && !cloud_chosen(app) {
		for i := p.entry_count; i > 1; i -= 1 do p.entries[i] = p.entries[i-1]
		n := copy(p.space_label[:], space_chat_label(app.locale, g_spaces.cur))
		p.entries[1] = {.Space_Chat, space_chat_draft(g_spaces.cur), string(p.space_label[:n]), ""}
		p.entry_count += 1
	}
	q := pp_query()
	h: u64 = 14695981039346656037
	pp_hash(&h, q)
	for e in p.entries[:p.entry_count] {
		pp_hash(&h, e.label)
		pp_hash(&h, e.path)
	}
	h = (h ~ g_folders.gen) * 1099511628211
	h = (h ~ u64(p.entry_count)) * 1099511628211
	if h == 0 do h = 1
	p.synced_gen = g_folders.gen
	p.synced_groups = app.group_count
	if h == p.key do return false
	prev_buf: [256]u8
	prev_len := copy(prev_buf[:], p.q_buf[:p.q_len])
	prev := string(prev_buf[:prev_len])
	p.key = h
	p.q_len = copy(p.q_buf[:], q)
	p.row_count = 0

	toks: [8]string
	tn := 0
	rest := strings.trim_space(q)
	for tok in strings.split_iterator(&rest, " ") {
		if len(tok) == 0 || tn >= len(toks) do continue
		toks[tn] = tok
		tn += 1
	}
	if tn == 0 {
		p.cache_valid = false
		for i in 0 ..< p.entry_count do pp_push(Pp_Row{entry = i, result = -1})
		return true
	}

	// "No project" answers its own first letters only: scattered matches would put it over projects.
	first := p.entries[0].label
	if t := strings.trim_space(q); len(t) <= len(first) && strings.equal_fold(first[:len(t)], t) do pp_push(Pp_Row{entry = 0, result = -1})

	pinned: [MAX_PROJECT_TARGETS + FOLDER_MAX_RECENTS]Folder_Pinned
	pn := 0
	for e in p.entries[1:p.entry_count] {
		path := strings.trim_right(e.path, "/")
		if len(path) == 0 || !path_abs(path) do continue
		pinned[pn] = Folder_Pinned{path = path, tier = e.kind == .Existing_Group ? .Project : .Git}
		pn += 1
	}
	// Cache os.is_dir(recent) per picker open + recents/index generation instead of stat()ing on every keystroke.
	rn := min(len(g_folders.recents), FOLDER_MAX_RECENTS)
	rh: u64 = 14695981039346656037
	rh = (rh ~ p.open_seq) * 1099511628211
	rh = (rh ~ g_folders.gen) * 1099511628211
	rh = (rh ~ u64(rn)) * 1099511628211
	for r in g_folders.recents[:rn] do pp_hash(&rh, r)
	if rh == 0 do rh = 1
	if rh != p.recent_key {
		p.recent_key = rh
		p.recent_count = rn
		for i in 0 ..< rn do p.recent_ok[i] = os.is_dir(g_folders.recents[i])
	}
	recents: for r, ri in g_folders.recents[:p.recent_count] {
		if pn >= len(pinned) do break
		if !p.recent_ok[ri] do continue // deleted or moved since
		for k in pinned[:pn] do if k.path == r do continue recents
		pinned[pn] = Folder_Pinned{path = r, tier = .Recent}
		pn += 1
	}
	// Typing more only narrows: rescan just the previous matching index entries (same rule as ⌘P).
	narrow := p.cache_valid && p.cache_gen == g_folders.gen && len(strings.trim_space(prev)) > 0 &&
		len(q) >= len(prev) && strings.has_prefix(q, prev)
	if narrow {
		clear(&p.cands)
		append(&p.cands, ..p.matched[:])
	}
	n := folder_search(&g_folders.index, pinned[:pn], g_folders.home, q, p.results[:], p.cands[:], narrow, &p.matched)
	p.cache_gen = g_folders.gen
	p.cache_valid = true
	found: [FOLDER_MAX_RESULTS]int // entry of each result
	listed: [MAX_PROJECT_TARGETS]bool
	listed[0] = true
	for i in 0 ..< n {
		found[i] = -1
		for e, ei in p.entries[1:p.entry_count] {
			if strings.trim_right(e.path, "/") != folder_result_path(&p.results[i]) do continue
			found[i] = ei + 1
			listed[ei + 1] = true
			break
		}
	}
	// Projects whose given name matches though their folder's doesn't (renamed, or no folder).
	for e, i in p.entries[:p.entry_count] {
		if listed[i] do continue
		row := Pp_Row{entry = i, result = -1}
		if pp_label_match(toks[:tn], e.label, &row.hl) do pp_push(row)
	}
	for i in 0 ..< n {
		row := Pp_Row{entry = found[i], result = i}
		if row.entry >= 0 {
			_ = pp_label_match(toks[:tn], p.entries[row.entry].label, &row.hl)
		} else {
			r := &p.results[i]
			row.hl.n = r.hl_n
			for k in 0 ..< r.hl_n do row.hl.r[k] = r.hl[k]
		}
		pp_push(row)
	}
	return true
}

@(private = "file")
pp_push :: proc(r: Pp_Row) {
	if g_pp.row_count >= len(g_pp.rows) do return
	g_pp.rows[g_pp.row_count] = r
	g_pp.row_count += 1
}

// Every token in the label; `hl` gets what matched.
pp_label_match :: proc(toks: []string, label: string, hl: ^Folder_Hl) -> bool {
	all := true
	for tok in toks {
		one: Folder_Hl
		if _, ok := folder_fuzzy(tok, label, &one); !ok {
			all = false
			continue
		}
		for k in 0 ..< one.n do folder_hl_add_sorted(hl, one.r[k])
	}
	return all
}

pp_row_kind :: proc(r: Pp_Row) -> Project_Target_Kind {
	return r.entry >= 0 ? g_pp.entries[r.entry].kind : .Discovered_Repo
}

pp_row_label :: proc(r: Pp_Row) -> string {
	return r.entry >= 0 ? g_pp.entries[r.entry].label : folder_result_name(&g_pp.results[r.result])
}

pp_row_path :: proc(r: Pp_Row) -> string {
	return r.entry >= 0 ? g_pp.entries[r.entry].path : folder_result_path(&g_pp.results[r.result])
}

pp_row_is_current :: proc(app: ^App_State, r: Pp_Row) -> bool {
	if r.entry < 0 do return false
	e := g_pp.entries[r.entry]
	cur, for_schedule := sched_ed_project_group()
	if !for_schedule do cur = app.new_chat_group
	return (e.kind == .No_Project || e.kind == .Space_Chat || e.kind == .Existing_Group) && e.group_idx == cur
}

// ── Layout ───────────────────────────────────────────────────────────────────

@(private = "file")
pp_content_h :: proc() -> f32 {
	return f32(max(1, g_pp.host > 0 ? pph_lines() : g_pp.row_count)) * PP_ROW_H // an empty list says so on one line
}

// The menu keeps its top edge while typing shortens the list. A window with no room below the pill
// puts it above, at full height, so the field doesn't move there either.
pp_popup_rect :: proc() -> Rect {
	w := min(PP_W, g_pp.vw - 20)
	chrome := PP_HEAD_H + PP_FOOT_H + PP_PAD * 2
	full := min(chrome + PP_LIST_ROWS * PP_ROW_H, g_pp.vh - 20)
	r := anchor_popup(g_pp.trigger, w, full, g_pp.vw, g_pp.vh)
	if r.y < g_pp.trigger.y {
		// Neither side fits it whole: stay below and scroll sooner, if a few rows show there.
		below := g_pp.vh - 10 - (g_pp.trigger.y + g_pp.trigger.h + 6)
		if below < chrome + 4 * PP_ROW_H do return r
		r.y = g_pp.trigger.y + g_pp.trigger.h + 6
		r.h = below
	}
	r.h = min(r.h, chrome + pp_content_h())
	return r
}

pp_list_rect :: proc() -> Rect {
	p := pp_popup_rect()
	return Rect{p.x, p.y + PP_HEAD_H + PP_PAD, p.w, max(0, p.h - PP_HEAD_H - PP_FOOT_H - PP_PAD * 2)}
}

pp_field_rect :: proc() -> Rect {
	p := pp_popup_rect()
	return Rect{p.x + 34, p.y + 5, p.w - 46, 34}
}

// Row i on screen; i == row_count is "Choose folder...".
pp_row_rect :: proc(i: int) -> Rect {
	p := pp_popup_rect()
	if i >= g_pp.row_count do return Rect{p.x + PP_PAD, p.y + p.h - PP_PAD - 32, p.w - PP_PAD * 2, 32}
	return pp_line_rect(i)
}

@(private = "file")
pp_line_rect :: proc(i: int) -> Rect {
	l := pp_list_rect()
	return Rect{l.x + PP_PAD, l.y + f32(i) * PP_ROW_H - g_pp.scroll + 1, l.w - PP_PAD * 2, PP_ROW_H - 2}
}

@(private = "file")
pp_row_at :: proc(x, y: f32) -> int {
	if rect_contains(pp_row_rect(g_pp.row_count), x, y) do return g_pp.row_count
	if !rect_contains(pp_list_rect(), x, y) do return -1
	for i in 0 ..< g_pp.row_count do if rect_contains(pp_row_rect(i), x, y) do return i
	return -1
}

@(private = "file")
pp_scroll_max :: proc() -> f32 {
	return max(0, pp_content_h() - pp_list_rect().h)
}

// Scrolls the highlighted row into view.
pp_follow :: proc(i: int) {
	if i >= 0 && i < g_pp.row_count {
		h := pp_list_rect().h
		y := f32(i) * PP_ROW_H
		if y < g_pp.scroll do g_pp.scroll = y
		if y + PP_ROW_H > g_pp.scroll + h do g_pp.scroll = y + PP_ROW_H - h
	}
	g_pp.scroll = clamp(g_pp.scroll, 0, pp_scroll_max())
}

// ── Input ────────────────────────────────────────────────────────────────────

// Text, marked text and editing keys while the menu is open. True when the menu took the event.
pp_field_event :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_PROJECT_TARGET_MENU do return false
	_ = field_handle_event(&g_pp.field, ev)
	if g_pp.host <= 0 && g_pp.key != 0 && string(g_pp.q_buf[:g_pp.q_len]) == pp_query() &&
	   g_pp.synced_gen == g_folders.gen && g_pp.synced_groups == app.group_count {
		return true
	}
	pp_sync(app)
	return true
}

pp_hover :: proc(app: ^App_State, x, y: f32) {
	if i := pp_row_at(x, y); i >= 0 do behavior_set_roving_index(&app.beh, ID_PROJECT_TARGET_MENU, i32(i))
}

pp_wheel :: proc(app: ^App_State, x, y, dy: f32) {
	g_pp.scroll = clamp(g_pp.scroll - dy, 0, pp_scroll_max())
	pp_hover(app, x, y)
}

// A press inside the menu, or on the pill that opened it.
pp_click :: proc(app: ^App_State, x, y: f32) {
	pp_sync(app)
	if !rect_contains(pp_popup_rect(), x, y) {
		behavior_dismiss_top(&app.beh)
		return
	}
	i := pp_row_at(x, y)
	if i < 0 || g_pp.host > 0 && pph_press(app, i) do return
	behavior_dismiss_top(&app.beh)
	pp_confirm(app, i)
}

pp_confirm :: proc(app: ^App_State, i: int) {
	if i < 0 || i > g_pp.row_count do return
	if g_pp.host > 0 {
		pph_confirm(app, i)
		return
	}
	if i == g_pp.row_count {
		pp_pick_target(app, Project_Target_Entry{kind = .Choose_Folder, group_idx = -1})
		return
	}
	r := g_pp.rows[i]
	if r.entry >= 0 {
		pp_pick_target(app, g_pp.entries[r.entry])
		return
	}
	path := folder_result_path(&g_pp.results[r.result])
	if !os.is_dir(path) {
		g_folders.index.built_unix = 0 // moved or deleted since it was indexed: look again next time
		return
	}
	pp_pick_target(app, Project_Target_Entry{kind = .Discovered_Repo, group_idx = -1, path = path})
	folder_recents_push(&g_folders, path)
	_ = folder_recents_save(&g_folders)
}

// The new chat's project, or the one of the schedule being edited.
pp_pick_target :: proc(app: ^App_State, entry: Project_Target_Entry) {
	if sched_ed_project_pick(app, entry) do return
	remote_folder_drop()
	execute_project_target_entry(app, entry)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

pp_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, roving: int, sc: f32, out_ime_rect: ^[4]f32) {
	pr := pp_popup_rect()
	sr := rect_scale_center(pr, sc)
	menu_rad := skin_surface_radius(th, 4, 12.0)
	pp_glass := glass_enabled()
	pp_tok: Glass_Token
	if pp_glass {
		pp_tok = glass_surface_begin(dl, GLASS_ID_POPOVER, sr, menu_rad)
	} else {
		draw_surface(dl, sr, 4, 12.0, th, 2)
		// Menu surfaces let a little of the page through; here that is the headline, right behind typed text.
		fill := surface_color(th, 4)
		fill.a = 1
		bdr := theme_skin(th).id != .Default ? th.border_strong : th.border
		draw_rect(dl, sr, fill, menu_rad, bdr, 1.0)
	}
	defer if pp_glass do glass_surface_end(dl, pp_tok)
	old := clip_push(dl, sr)
	defer dl.clip = old

	fr := pp_field_rect()
	if theme_skin(th).input_style != .Flat {
		well_r := Rect{pr.x + 8, pr.y + 8, pr.w - 16, PP_HEAD_H - 16}
		_ = skin_draw_input_well(dl, well_r, 2.0, th, app.beh.focused_id == ID_PROJECT_FILTER)
	}
	draw_ui_icon(dl, .Search_Md, pr.x + 20, fr.y + fr.h * 0.5, 13.0, th.text_muted)
	draw_ff_text_input(dl, fr, &g_pp.field, g_pp.host > 0 ? rtr(app.locale, .Folder_Search) : tr(app.locale, .Folder_Placeholder), app.beh.focused_id == ID_PROJECT_FILTER, th, out_ime_rect, 0, true)
	if !skin_draw_groove(dl, pr.x + 2, pr.y + PP_HEAD_H - 1, max(0, pr.w - 4), th) {
		draw_rect(dl, Rect{pr.x, pr.y + PP_HEAD_H - 1, pr.w, 1}, th.border)
	}

	lr := pp_list_rect()
	if g_pp.row_count == 0 {
		er := Rect{lr.x + 20, lr.y, lr.w - 40, PP_ROW_H}
		draw_text_ellipsized(dl, g_pp.host > 0 ? g_pph.note : tr(app.locale, folder_indexing() ? .Folder_Indexing : .No_Matches), er.x, er, er.w, 12.5, th.text_muted, .Regular)
	} else {
		list_old := clip_push(dl, lr)
		fade := scroll_fade_push(dl, lr, g_pp.scroll, pp_content_h())
		i0 := clamp(int(g_pp.scroll / PP_ROW_H), 0, g_pp.row_count)
		i1 := min(g_pp.row_count, i0 + int(math.ceil(lr.h / PP_ROW_H)) + 1)
		for i in i0 ..< i1 do pp_draw_row(dl, app, i, i == roving, th)
		if g_pp.host > 0 && len(g_pph.note) > 0 {
			nr := pp_line_rect(g_pp.row_count)
			draw_text_ellipsized(dl, g_pph.note, nr.x + 14, nr, nr.w - 28, 12.5, th.text_muted, .Regular)
		}
		dl.fade = fade
		dl.clip = list_old
	}

	cr := pp_row_rect(g_pp.row_count)
	if !skin_draw_groove(dl, pr.x + 2, pr.y + pr.h - PP_FOOT_H, max(0, pr.w - 4), th) {
		draw_rect(dl, Rect{pr.x, pr.y + pr.h - PP_FOOT_H, pr.w, 1}, th.border)
	}
	foot, foot_ok := tr(app.locale, .Choose_Folder), true
	if g_pp.host > 0 do foot, foot_ok = pph_foot(app)
	on := roving == g_pp.row_count && foot_ok
	if on {
		if !skin_draw_menu_row(dl, cr, th, true, 8.0) do draw_rect(dl, cr, th.hover_fill, 8.0)
	}
	c_ic := on ? skin_selection_fg(th, true, th.text) : th.text_muted
	c_tx := on ? skin_selection_fg(th, true, th.text) : foot_ok ? th.text_secondary : th.text_muted
	if g_pp.host > 0 && len(g_pph.typed) > 0 do draw_check_icon(dl, cr.x + 15.0, cr.y + cr.h * 0.5, c_ic)
	else do draw_plus_icon(dl, cr.x + 15.0, cr.y + cr.h * 0.5, c_ic, 3.8)
	draw_text_ellipsized(dl, foot, cr.x + 28.0, cr, max(16.0, cr.w - 40.0), 12.5, c_tx, .Regular)
}

@(private = "file")
pp_draw_row :: proc(dl: ^Draw_List, app: ^App_State, i: int, on: bool, th: ^Theme) {
	ir := pp_row_rect(i)
	mid := ir.y + ir.h * 0.5
	label, shown, root: string
	hl: Folder_Hl
	cur, chat, up, deeper: bool
	buf: [600]u8
	if g_pp.host > 0 {
		row := &g_pph.rows[i]
		label, shown, root, hl = row.label, row.shown, row.root, row.hl
		cur, chat, up, deeper = pph_is_current(app, row^), row.kind == .Home, row.kind == .Up, row.kind == .Open
	} else {
		row := g_pp.rows[i]
		label, root, hl = pp_row_label(row), pp_row_path(row), row.hl
		shown = folder_display_path(root, g_folders.home, buf[:])
		cur, chat = pp_row_is_current(app, row), pp_row_kind(row) == .No_Project || pp_row_kind(row) == .Space_Chat
	}
	if on {
		if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
	}
	ic := on ? skin_selection_fg(th, true, th.text) : (cur ? th.text : th.text_muted)
	if chat {
		draw_chat_icon(dl, ir.x + 15.0, mid, ic, 12.5)
	} else if up {
		draw_ui_icon(dl, .Arrow_Up, ir.x + 15.0, mid, 12.5, ic)
	} else if len(root) == 0 || !draw_project_icon(dl, root, ir.x + 15.0, mid, 14, th, 1, false) {
		draw_files_icon(dl, ir.x + 15.0, mid, ic, 12.5)
	}
	tx := ir.x + 28.0
	avail := max(0, ir.x + ir.w - (cur || deeper ? f32(28) : f32(10)) - tx)
	name_w := min(measure_text(label, 12.5, .Regular) + 1, len(shown) > 0 ? avail * 0.62 : avail)
	col := on ? skin_selection_fg(th, true, th.text) : (cur ? th.text : th.text_secondary)
	hi_col := on ? skin_selection_fg(th, true, th.text) : th.text
	sub_col := on ? skin_selection_sub_fg(th, true, th.text_muted) : th.text_muted
	if hl.n > 0 {
		draw_highlighted_line(dl, label, hl.r[:hl.n], tx, ir, name_w, 12.5, col, hi_col)
	} else {
		draw_text_ellipsized(dl, label, tx, ir, name_w, 12.5, col, .Regular)
	}
	if pw := avail - name_w - 10; len(shown) > 0 && pw > 24 do draw_text_ellipsized(dl, shown, tx + name_w + 10, ir, pw, 11.0, sub_col, .Regular)
	if deeper do draw_ui_icon(dl, .Chevron_Right, ir.x + ir.w - 14.0, mid, 12.0, sub_col)
	if cur do draw_check_icon(dl, ir.x + ir.w - 14.0, mid, on ? skin_selection_fg(th, true, th.text_secondary) : th.text_secondary)
}

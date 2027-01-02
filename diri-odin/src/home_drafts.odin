package diri

// New-session drafts: the ⌘T view as a sidebar row ("New session") at the top of its project folder.
//
// A draft is client-side only (no daemon thread). Every entry point (⌘T, ⌘N, the sidebar New row, a
// project's '+', ⌘P, the command palette, a launcher's Chat item) goes through start_new_chat_home, which
// stashes the draft being left and enters this project's draft: the existing one (its composer text,
// model, branch / worktree choice restored), the project's ⌘D draft pane if it has one, or a new one.
// So there is at most one draft per project.
//
// The first send / terminal / note / browser started from a draft marks it pending; as soon as the new
// session is selected the draft row is dropped in that same frame. New sessions land at the top of their
// project folder, exactly where the draft row was, and the selection moves with them.
//
// Drafts persist in ~/.diri-odin/layout.json ("drafts": [{"project","text","model","wt","branch"}]).
// Cost: per frame, one pass over the used drafts (path compare) and a byte compare of the composer.

import "core:math/bits"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

MAX_HOME_DRAFTS :: 33 // unsent texts kept at once, one per project (only touched when used)
HOME_DRAFT_TEXT :: FIELD_CAP + 8192 // typed text plus quotes as markdown (composer_quotes.odin)
HOME_DRAFT_MAX_ATTS :: 8
HOME_DRAFT_ATT_CAP :: 1024

Home_Draft :: struct {
	used:       bool,
	pending:    bool, // sent / launched: dropped once the session it started is selected
	group:      int,  // -1 = no project
	path_buf:   [256]u8,
	path_len:   int,
	text_buf:   [HOME_DRAFT_TEXT]u8,
	text_len:   int,
	att_buf:    [HOME_DRAFT_MAX_ATTS][HOME_DRAFT_ATT_CAP]u8,
	att_len:    [HOME_DRAFT_MAX_ATTS]int,
	att_count:  int,
	model_buf:  [96]u8,
	model_len:  int,
	worktree:   bool,
	branch_buf: [CHECKOUT_BRANCH_CAP]u8,
	branch_len: int,
	serial:     u32, // the pane it was, for ⌘Z (split_hold.odin)
}

Home_Drafts :: struct {
	d:    [MAX_HOME_DRAFTS]Home_Draft,
	cur1: int, // draft bound to the plain ⌘T view, + 1 (0 = none)
	rev:  u32, // bumped on any change (layout.json signature)
	gone:    Home_Draft, // the last one discarded with text in it, for ⌘Z
	gone_c0: int,        // closed sessions on the undo stack then
	gone_tick: u32,      // splits.odin, undo_tick_next
	went:    [16]u32, // panes that became drafts, the newest first, for ⌘Z (split_hold.odin)
	pane:    struct { // what the last draft that became a pane was set to, for when it comes back
		serial:     u32,
		model_buf:  [96]u8,
		model_len:  int,
		worktree:   bool,
		branch_buf: [CHECKOUT_BRANCH_CAP]u8,
		branch_len: int,
	},
}

// ── Lookup ──────────────────────────────────────────────────────────────────

@(private = "file")
hd_group_path :: proc(app: ^App_State, g: int) -> string {
	if g < 0 || g >= app.group_count || app.groups[g].path_len <= 0 do return ""
	return strings.trim_right(sidebar_group_path(&app.groups[g]), "/")
}

hd_text :: proc(d: ^Home_Draft) -> string {return string(d.text_buf[:d.text_len])}

// The plain ⌘T view (not a ⌘D draft pane).
hd_on_home :: proc(app: ^App_State) -> bool {
	return (app.active_agent < 0 || app.active_agent >= app.agent_count) && app.split_home_draft == 0
}

home_draft_find :: proc(app: ^App_State, group: int) -> int {
	for i in 0 ..< MAX_HOME_DRAFTS {
		if app.home_drafts.d[i].used && app.home_drafts.d[i].group == group do return i
	}
	return -1
}

home_draft_count :: proc(app: ^App_State) -> int {
	n := 0
	for i in 0 ..< MAX_HOME_DRAFTS do if app.home_drafts.d[i].used do n += 1
	return n
}

hd_current :: proc(app: ^App_State) -> int {
	i := app.home_drafts.cur1 - 1
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return -1
	return i
}

// Selected = it is what the workspace shows.
home_draft_selected :: proc(app: ^App_State, i: int) -> bool {
	return hd_on_home(app) && hd_current(app) == i
}

// Group indices move when projects are reordered: re-resolve by path. False = its project is gone.
@(private = "file")
hd_resolve :: proc(app: ^App_State, d: ^Home_Draft) -> bool {
	if d.group < 0 do return true
	want := string(d.path_buf[:d.path_len])
	if d.group < app.group_count && (d.path_len == 0 || hd_group_path(app, d.group) == want) do return true
	if d.path_len == 0 do return false
	for gi in 0 ..< app.group_count {
		if hd_group_path(app, gi) == want {
			d.group = gi
			return true
		}
	}
	return false
}

@(private = "file")
hd_set_group :: proc(app: ^App_State, d: ^Home_Draft, g: int) {
	d.group = g
	if k := space_draft_index(g); k >= 0 {
		ws_set(d.path_buf[:], &d.path_len, space_chat_path(space_chat_id(k)))
		return
	}
	ws_set(d.path_buf[:], &d.path_len, hd_group_path(app, g))
}

@(private = "file")
hd_alloc :: proc(app: ^App_State, g: int) -> int {
	for i in 0 ..< MAX_HOME_DRAFTS {
		d := &app.home_drafts.d[i]
		if d.used do continue
		d^ = Home_Draft{used = true}
		hd_set_group(app, d, g)
		app.home_drafts.rev += 1
		return i
	}
	return -1
}

home_draft_remove :: proc(app: ^App_State, i: int, undo := false) {
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	d := &app.home_drafts.d[i]
	thread_draft_closed(app, td_key_home(string(d.path_buf[:d.path_len])), undo) // its pasted text and chips (thread_drafts.odin)
	app.home_drafts.d[i] = {}
	if app.home_drafts.cur1 == i + 1 do app.home_drafts.cur1 = 0
	app.home_drafts.rev += 1
}

// ── Composer <-> draft ──────────────────────────────────────────────────────

// Copies the composer, attachments, model and checkout choice into draft `i` (only what changed).
// Tokens are exported as they would be sent, "[Image N]" / "[File N]" or the quoted words, so raw PUA runes never leak into labels or JSON.
@(private = "file")
hd_store :: proc(app: ^App_State, i: int) {
	d := &app.home_drafts.d[i]
	raw := field_str(&app.composer_field)
	if inline_has_tok(raw) || len(app.composer_attachments) > 0 {
		composer_inline_sync(app)
		raw = field_str(&app.composer_field)
	}
	txt := composer_inline_export(app, raw) // no copy without tokens
	if len(txt) > HOME_DRAFT_TEXT do txt = txt[:HOME_DRAFT_TEXT]
	if txt != hd_text(d) {
		d.text_len = copy(d.text_buf[:], txt)
		app.home_drafts.rev += 1
	}
	n_att := min(len(app.composer_attachments), HOME_DRAFT_MAX_ATTS)
	att_changed := n_att != d.att_count
	if !att_changed {
		for k in 0 ..< n_att {
			if app.composer_attachments[k] != string(d.att_buf[k][:d.att_len[k]]) {
				att_changed = true
				break
			}
		}
	}
	if att_changed {
		d.att_count = n_att
		for k in 0 ..< n_att {
			ws_set(d.att_buf[k][:], &d.att_len[k], app.composer_attachments[k])
		}
		app.home_drafts.rev += 1
	}
	mid := model_selected_id()
	if mid != string(d.model_buf[:d.model_len]) {
		ws_set(d.model_buf[:], &d.model_len, mid)
		app.home_drafts.rev += 1
	}
	// The checkout pill describes the project it last loaded; only record it for this draft's project.
	// A sandbox is where the session runs, not part of the draft.
	c := &app.checkout
	if d.group >= 0 && c.mode != .Sandbox && c.loaded_path_len > 0 && string(c.loaded_path_buf[:c.loaded_path_len]) == hd_group_path(app, d.group) {
		wt := c.mode == .New_Worktree
		br := c.selected_branch_len > 0 ? string(c.selected_branch_buf[:c.selected_branch_len]) : ""
		if wt != d.worktree || br != string(d.branch_buf[:d.branch_len]) {
			d.worktree = wt
			ws_set(d.branch_buf[:], &d.branch_len, br)
			app.home_drafts.rev += 1
		}
	}
}

// Loads draft `i` into the composer, attachments, model picker and checkout pill.
@(private = "file")
hd_apply :: proc(app: ^App_State, i: int) {
	d := &app.home_drafts.d[i]
	if d.att_count > 0 || len(app.composer_attachments) > 0 {
		atts: [HOME_DRAFT_MAX_ATTS]string
		for k in 0 ..< d.att_count do atts[k] = string(d.att_buf[k][:d.att_len[k]])
		composer_load_prompt(app, hd_text(d), atts[:d.att_count])
		composer_quotes_absorb(app)
		composer_inline_baseline(&app.composer_field)
	} else {
		field_clear(&app.composer_field)
		if d.text_len > 0 do _ = field_append_text(&app.composer_field, hd_text(d), true)
		composer_quotes_absorb(app)
	}
	if d.model_len > 0 do model_select_id(app, string(d.model_buf[:d.model_len]))
	if p := hd_group_path(app, d.group); len(p) > 0 {
		if app.checkout.mode != .Sandbox do app.checkout.mode = d.worktree ? .New_Worktree : .Local
		checkout_sync_for_path(&app.checkout, p)
		if checkout_apply_remembered(&app.checkout) {
			// the project's last pick wins over what this draft was left with
		} else if d.branch_len > 0 {
			checkout_set_selected_branch(&app.checkout, string(d.branch_buf[:d.branch_len]), d.worktree)
		} else if d.worktree {
			checkout_set_selected_branch(&app.checkout, checkout_default_worktree_base(&app.checkout), false)
		} else {
			checkout_set_selected_branch(&app.checkout, checkout_current_branch(&app.checkout), false)
		}
	}
}

// Drafts whose project is gone, and pending drafts whose session is now shown, are dropped.
@(private = "file")
hd_reap :: proc(app: ^App_State) {
	for i in 0 ..< MAX_HOME_DRAFTS {
		d := &app.home_drafts.d[i]
		if !d.used do continue
		if !hd_resolve(app, d) || (d.pending && !hd_on_home(app)) do home_draft_remove(app, i)
	}
}

// The ⌘T view moved to another project (project pill): the draft follows unless that project already
// has one, in which case the non-empty draft wins and an empty one is dropped.
@(private = "file")
hd_rehome :: proc(app: ^App_State, i: int) {
	g := app.new_chat_group
	other := home_draft_find(app, g)
	d := &app.home_drafts.d[i]
	if other < 0 || (app.home_drafts.d[other].text_len == 0 && app.home_drafts.d[other].att_count == 0) {
		if other >= 0 do home_draft_remove(app, other)
		was := td_key_home(string(d.path_buf[:d.path_len]))
		hd_set_group(app, d, g)
		thread_draft_rename(app, was, td_key_home(string(d.path_buf[:d.path_len]))) // thread_drafts.odin
		app.home_drafts.rev += 1
		return
	}
	if d.text_len == 0 && d.att_count == 0 && app.composer_field.len == 0 && len(app.composer_attachments) == 0 && g_paste_chips.n == 0 && g_secret_chips.n == 0 do home_draft_remove(app, i)
	app.home_drafts.cur1 = other + 1
	hd_apply(app, other)
}

// ── Entry points (main.odin call sites) ─────────────────────────────────────

// Once per frame, before the sidebar is laid out.
home_draft_frame_sync :: proc(app: ^App_State) {
	hd_reap(app)
	if !hd_on_home(app) {
		app.home_drafts.cur1 = 0
		return
	}
	i := hd_current(app)
	if i < 0 do return
	d := &app.home_drafts.d[i]
	if d.group != app.new_chat_group {
		hd_rehome(app, i)
		i = hd_current(app)
		if i < 0 do return
		d = &app.home_drafts.d[i]
	}
	if d.pending {
		if app.composer_field.len == 0 && len(app.composer_attachments) == 0 do return // sent: keep showing what was sent until it lands
		d.pending = false
	}
	hd_store(app, i)
}

// start_new_chat_home, before it changes anything: keep what the current draft holds.
home_draft_stash :: proc(app: ^App_State) {
	hd_reap(app)
	defer {
		composer_quotes_clear() // the caller clears the composer text next
		composer_clear_attachments(app)
	}
	if !hd_on_home(app) do return
	if i := hd_current(app); i >= 0 && !app.home_drafts.d[i].pending do hd_store(app, i)
}

// Leaving the ⌘T view for a session: the typed text stays with the draft, not the session's composer.
home_draft_leave :: proc(app: ^App_State) {
	if !hd_on_home(app) do return
	i := hd_current(app)
	if i < 0 {
		// A home nobody opened (the last session on screen was closed): what was typed becomes its project's draft.
		chips := app == &g_app && g_paste_chips.n + g_secret_chips.n > 0
		if len(strings.trim_space(field_str(&app.composer_field))) == 0 && len(app.composer_attachments) == 0 && !chips do return
		if home_draft_find(app, app.new_chat_group) >= 0 { // which has one already: kept in the stash instead
			if app == &g_app do _ = prompt_stash_save(app)
			return
		}
		i = hd_alloc(app, app.new_chat_group)
		if i < 0 do return
		if chips { // or they would follow into the next chat shown
			d := &app.home_drafts.d[i]
			app.thread_drafts.bound = td_key_home(string(d.path_buf[:d.path_len]))
			thread_draft_leave(app)
		}
	}
	if !app.home_drafts.d[i].pending do hd_store(app, i)
	app.home_drafts.cur1 = 0
	field_clear(&app.composer_field)
	composer_quotes_clear()
	composer_clear_attachments(app)
}

// start_new_chat_home, after new_chat_group is resolved: enter this project's single draft.
home_draft_enter :: proc(app: ^App_State) {
	g := app.new_chat_group
	i := home_draft_find(app, g)
	if i >= 0 && app.home_drafts.d[i].pending {
		home_draft_remove(app, i) // already sent: it is becoming its session; start a fresh one
		i = -1
	}
	if i < 0 {
		// The project's draft is a ⌘D pane: focus that pane.
		for s in 0 ..< MAX_SPLITS {
			sp := &app.splits[s]
			if !sp.active do continue
			for p in 0 ..< sp.pane_count {
				if split_is_draft(sp, p) && sp.draft_group[p] == g {
					split_focus_draft(app, s, p)
					return
				}
			}
		}
		i = hd_alloc(app, g)
		if i < 0 do return
		hd_store(app, i)
	} else {
		hd_apply(app, i)
	}
	app.home_drafts.cur1 = i + 1
}

// ⌘D pane `serial` outlived its split (splits.odin): what was typed in it becomes project `g`'s draft,
// after what that one holds already. `shown`: it is on screen, so it is a draft even while empty.
home_draft_from_pane :: proc(app: ^App_State, serial: u32, g: int, shown: bool) {
	key := td_key_pane(serial)
	text, atts, has := thread_draft_words(app, key)
	copy(app.home_drafts.went[1:], app.home_drafts.went[:])
	app.home_drafts.went[0] = serial
	i := home_draft_find(app, g)
	if i >= 0 && app.home_drafts.d[i].pending {
		home_draft_remove(app, i)
		i = -1
	}
	if i >= 0 && !has do return
	if i < 0 {
		if !has && !shown do return
		i = hd_alloc(app, g)
		if i < 0 do return
		d := &app.home_drafts.d[i]
		d.serial = serial
		if p := &app.home_drafts.pane; p.serial == serial {
			d.model_buf, d.model_len, d.worktree = p.model_buf, p.model_len, p.worktree
			d.branch_buf, d.branch_len = p.branch_buf, p.branch_len
		}
	}
	if !has do return
	d := &app.home_drafts.d[i]
	fresh := d.text_len == 0 && d.att_count == 0
	if fresh do d.serial = serial
	// What it has a number for comes after what is there.
	text = inline_refs_shift(text, atts, d.att_count + int(bits.count_ones(inline_quote_mask(hd_text(d)))))
	if d.text_len > 0 && len(text) > 0 do d.text_len += copy(d.text_buf[d.text_len:], "\n\n")
	d.text_len += copy(d.text_buf[d.text_len:], text)
	for a in atts {
		if d.att_count >= HOME_DRAFT_MAX_ATTS do break
		ws_set(d.att_buf[d.att_count][:], &d.att_len[d.att_count], a)
		d.att_count += 1
	}
	thread_draft_quotes_drop(app, key) // in `text` now
	if fresh do thread_draft_rename(app, key, td_key_home(string(d.path_buf[:d.path_len]))) // pasted text and chips
	app.home_drafts.rev += 1
}

// ⌘D pane `serial` is going, its split may stay: its words become project `g`'s draft, also when that one is
// on screen. `keep`: it stays a draft even while empty.
home_draft_take_pane :: proc(app: ^App_State, serial: u32, g: int, keep := false) {
	on := hd_on_home(app) && app.new_chat_group == g
	if on {
		if _, _, has := thread_draft_words(app, td_key_pane(serial)); !has do return
		thread_draft_leave(app)
		home_draft_stash(app)
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
		app.home_drafts.cur1 = 0
	}
	home_draft_from_pane(app, serial, g, keep)
	if on do start_new_chat_home(app, g)
}

// The other way: draft `i` goes on as ⌘D pane `serial`, with its words. The caller has the pane.
home_draft_to_pane :: proc(app: ^App_State, i: int, serial: u32) {
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	if home_draft_selected(app, i) {
		thread_draft_leave(app)
		home_draft_stash(app)
		field_clear(&app.composer_field)
	}
	d := &app.home_drafts.d[i]
	p := &app.home_drafts.pane
	p^ = {serial = serial, model_buf = d.model_buf, model_len = d.model_len, worktree = d.worktree, branch_buf = d.branch_buf, branch_len = d.branch_len}
	atts: [HOME_DRAFT_MAX_ATTS]string
	for k in 0 ..< d.att_count do atts[k] = string(d.att_buf[k][:d.att_len[k]])
	thread_draft_from_home(app, td_key_home(string(d.path_buf[:d.path_len])), td_key_pane(serial), hd_text(d), atts[:d.att_count]) // thread_drafts.odin
	d^ = {}
	if app.home_drafts.cur1 == i + 1 do app.home_drafts.cur1 = 0
	app.home_drafts.rev += 1
}

// The draft on the plain ⌘T view; one is made when nobody opened it. -1 = it can't be told which, or it was just sent.
home_draft_shown :: proc(app: ^App_State) -> int {
	if !hd_on_home(app) do return -1
	i := hd_current(app)
	if i < 0 {
		if home_draft_find(app, app.new_chat_group) >= 0 do return -1
		i = hd_alloc(app, app.new_chat_group)
		if i < 0 do return -1
		app.home_drafts.cur1 = i + 1
		hd_store(app, i)
	}
	return app.home_drafts.d[i].pending ? -1 : i
}

// Pane `serial` became a draft, or its words joined the one there was; no session took it.
home_draft_went :: proc(app: ^App_State, serial: u32) -> bool {
	for s in app.home_drafts.went do if s == serial do return serial != 0
	return false
}

// The draft that was pane `serial`.
home_draft_of_pane :: proc(app: ^App_State, serial: u32) -> int {
	if serial != 0 do for &d, i in app.home_drafts.d do if d.used && !d.pending && d.serial == serial do return i
	return -1
}

// A send, terminal, note or browser is starting from the ⌘T view: the draft becomes that session.
home_draft_note_start :: proc(app: ^App_State) {
	if !hd_on_home(app) do return
	i := hd_current(app)
	if i < 0 do return
	hd_store(app, i)
	app.home_drafts.d[i].pending = true
}

// Sidebar row click.
home_draft_select :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	if home_draft_selected(app, i) {
		app.beh.focused_id = ID_COMPOSER_INPUT
		return
	}
	start_new_chat_home(app, app.home_drafts.d[i].group)
}

// Sidebar ✕, ⌘W, middle-click: drop the draft; if it was on screen, go back to the previous session.
home_draft_discard :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	shown := home_draft_selected(app, i)
	if len(strings.trim_space(hd_text(&app.home_drafts.d[i]))) > 0 || app.home_drafts.d[i].att_count > 0 {
		app.home_drafts.gone = app.home_drafts.d[i]
		app.home_drafts.gone_c0 = app.undo_closed_count
		app.home_drafts.gone_tick = undo_tick_next(app)
	}
	home_draft_remove(app, i, undo = true)
	if !shown do return
	field_clear(&app.composer_field)
	composer_quotes_clear()
	composer_clear_attachments(app)
	next := sbc_next(app, nil) // sidebar_close.odin
	sbc_land(app, &next)
}

// ⌘Z / ⇧⌘T: the draft discarded last comes back, unless a session was closed after it or its project
// has a new draft with text.
home_draft_undo :: proc(app: ^App_State) -> bool {
	h := &app.home_drafts
	if !h.gone.used || app.undo_closed_count > h.gone_c0 do return false
	back := h.gone
	h.gone.used = false
	if !hd_resolve(app, &back) do return false
	home_draft_stash(app)
	if hd_on_home(app) {
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
	}
	h.cur1 = 0
	i := home_draft_find(app, back.group)
	if i >= 0 && (h.d[i].text_len > 0 || h.d[i].att_count > 0) do return false
	if i < 0 do i = hd_alloc(app, back.group)
	if i < 0 do return false
	back.pending = false
	h.d[i] = back
	h.rev += 1
	start_new_chat_home(app, back.group)
	return true
}

// ── Sidebar rows (sidebar_g.odin layout, main.odin draw / click) ────────────

// Does project `grp`'s folder need to show for its draft alone?
home_draft_shows_folder :: proc(app: ^App_State, grp: int) -> bool {
	if app.sbg.scope != 0 do return false
	room, _ := split_hold_draft_room(app, grp)
	return room || home_draft_find(app, grp) >= 0
}

// Emits the draft row of `grp` (-1 = no project) at `y`. Returns the new y.
home_draft_emit_row :: proc(app: ^App_State, sg: ^Sidebar_Geom, grp: int, collapsed: bool, x, w, y, row_h, row_step: f32) -> f32 {
	if !spaces_lists(grp) do return y // spaces.odin
	i := home_draft_find(app, grp)
	if sg.row_count >= len(sg.rows) do return y
	if i < 0 { // a draft's pane in hand, or the page a session is being brought to
		room, si := split_hold_draft_room(app, grp) // split_hold.odin
		if !room || collapsed || (app.sbg.scope != 0 && app.sbg.scope != grp + 1) do return y
		if si >= 0 {
			sg.rows[sg.row_count] = Sidebar_Hit_Row{.Split, -1, si, {x, y, w, row_h}}
			sg.row_close_r[sg.row_count], sg.sbg.act_r[sg.row_count] = {}, {}
			sg.sbg.meta[sg.row_count] = Sbg_Row_Meta{section = grp < 0 ? .Ungrouped : .Active, in_folder = grp >= 0}
			sg.row_count += 1
		}
		return y + row_step
	}
	if split_hold_draft_placed(app, grp) do return y // listed with the split it would join
	d := &app.home_drafts.d[i]
	if d.pending && !hd_on_home(app) do return y // already became its session this frame
	if grp >= 0 && app.sbg.scope != 0 && app.sbg.scope != grp + 1 do return y
	if grp < 0 && app.sbg.scope != 0 do return y
	if collapsed && !home_draft_selected(app, i) do return y
	ri := sg.row_count
	rr := Rect{x, y, w, row_h}
	sg.rows[ri] = Sidebar_Hit_Row{.Draft, i, -1, rr}
	sg.row_close_r[ri] = Rect{rr.x + rr.w - 8 - 22, rr.y + (rr.h - 22) * 0.5, 22, 22}
	sg.sbg.meta[ri] = Sbg_Row_Meta{section = grp < 0 ? .Ungrouped : .Active, in_folder = grp >= 0}
	sg.sbg.act_r[ri] = {}
	sg.row_count += 1
	return y + row_step
}

// Draft row label: the composer's first line, else "Untitled".
home_draft_label :: proc(app: ^App_State, i: int) -> string {
	d := &app.home_drafts.d[i]
	s := strings.trim_space(inline_runes_to_text(user_bubble_body(prompt_preview(hd_text(d))))) // typed text, never raw PUA runes
	if nl := strings.index_byte(s, '\n'); nl >= 0 do s = strings.trim_space(s[:nl])
	return len(s) > 0 ? s : tr(app.locale, .Draft_Untitled)
}

home_draft_draw_row :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, ri: int, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked, is_floating: bool, vp_top, vp_bot: f32) {
	row := sg.rows[ri]
	i := row.agent_idx
	if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
	g := app.home_drafts.d[i].group
	if (is_floating && app.sb_drag.kind == .Group && g == app.sb_drag.src_idx) || sb_settling(app, .Group, g) do return
	rr := row.r
	if g >= 0 && g < app.group_count do rr.y += app.groups[g].y_off_sp.value
	if rr.y + rr.h < vp_top || rr.y > vp_bot || split_row_lifted(app, row) do return
	sel := home_draft_selected(app, i)
	hov := !blocked && !is_floating && rect_contains(rr, mx, my)
	if sel {
		if !skin_draw_selection_row(dl, skin_list_row_rect(th, rr, SBG_MARGIN), rr.h * 0.5, th) do draw_rect(dl, rr, th.active_fill, rr.h * 0.5)
	}
	sel_classic := sel && skin_has_classic_selection(th)
	sel_invert := sel_classic && skin_selection_inverts(th)
	mid := rr.y + rr.h * 0.5
	// An entry, not a button: the chosen model's logo, faded because nothing has been sent yet.
	d := &app.home_drafts.d[i]
	lid := sel ? model_current(app).logo_id : model_spec_by_id(string(d.model_buf[:d.model_len])).logo_id
	sel_logo := skin_selection_fg(th, true, Color{1, 1, 1, 1})
	sel_logo[3] = 0.92
	p_th := skin_sidebar_theme(th)
	pth := &p_th
	ink := row_ink_for(pth, sel) // row_ink.odin
	logo_col := sel_invert ? sel_logo : row_ink(&ink, dim(agent_logo_tint(lid, pth), sel_classic ? 1 : 0.45))
	draw_agent_logo(dl, lid, rr.x + 16, mid, 12.5, logo_col)
	typed := d.text_len > 0 || d.att_count > 0
	tcol := sel_classic ? skin_selection_fg(th, true, th.text) : (typed ? pth.text : pth.text_muted)
	slot_w: f32 = hov ? 36 : 14 + measure_text(tr(app.locale, .Draft_Label), sm.cap_pt - 1.0, .Regular) + 10
	tx := rr.x + 32
	label := home_draft_label(app, i)
	if k := space_draft_index(g); k >= 0 && !typed do label = space_chat_label(app.locale, k)
	draw_text_ellipsized(dl, label, tx, rr, max(0, rr.x + rr.w - slot_w - tx), sm.body_pt - 0.5, tcol, .Regular)
	if hov {
		cr := sg.row_close_r[ri]
		cr.y = rr.y + (rr.h - cr.h) * 0.5
		ch := rect_contains(cr, mx, my)
		if ch do draw_rect(dl, cr, sel_invert ? (skin_selection_is_dark_bg(th) ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.14}) : pth.hover_fill, 6.0)
		x_col := sel_invert ? sel_logo : (ch ? pth.text : pth.text_secondary)
		draw_ui_icon(dl, .X_Close, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, 12.0, x_col)
		tip_hov(ch, cr, tr(app.locale, .Tip_Discard_Draft), "", i)
	} else {
		col := sel_classic ? skin_selection_sub_fg(th, true, th.text_muted) : pth.text_muted
		if !sel_classic do col[3] *= 0.8
		draw_text_right(dl, tr(app.locale, .Draft_Label), rr, 14, sm.cap_pt - 1.0, col, .Regular)
	}
}

home_draft_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, ri: int, x, y: f32) {
	i := sg.rows[ri].agent_idx
	if rect_contains(sg.row_close_r[ri], x, y) {
		sbc_close_draft(app, i)
	} else {
		home_draft_select(app, i)
	}
}

// ── layout.json ─────────────────────────────────────────────────────────────

home_draft_write_json :: proc(app: ^App_State, sb: ^strings.Builder) {
	n := 0
	for i in 0 ..< MAX_HOME_DRAFTS {
		d := &app.home_drafts.d[i]
		if !d.used || d.pending do continue
		strings.write_string(sb, n == 0 ? `,"drafts":[` : ",")
		n += 1
		strings.write_string(sb, `{"project":`)
		json_write_str(sb, string(d.path_buf[:d.path_len]))
		strings.write_string(sb, `,"text":`)
		json_write_str(sb, hd_text(d))
		strings.write_string(sb, `,"model":`)
		json_write_str(sb, string(d.model_buf[:d.model_len]))
		strings.write_string(sb, d.worktree ? `,"wt":true` : `,"wt":false`)
		strings.write_string(sb, `,"branch":`)
		json_write_str(sb, string(d.branch_buf[:d.branch_len]))
		if d.att_count > 0 {
			strings.write_string(sb, `,"attachments":[`)
			for k in 0 ..< d.att_count {
				if k > 0 do strings.write_byte(sb, ',')
				json_write_str(sb, string(d.att_buf[k][:d.att_len[k]]))
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	if n > 0 do strings.write_byte(sb, ']')
}

home_draft_read_json :: proc(app: ^App_State, root: json.Object) {
	arr, ok := root["drafts"].(json.Array)
	if !ok do return
	for v in arr {
		o, is_obj := v.(json.Object)
		if !is_obj do continue
		path := strings.trim_right(json_obj_str(o, "project", ""), "/")
		g := -1
		if len(path) > 0 {
			for gi in 0 ..< app.group_count {
				if hd_group_path(app, gi) == path {
					g = gi
					break
				}
			}
			if k := space_folder_index(path); k >= 0 do g = space_chat_draft(k)
			else if g < 0 do continue // project removed
		}
		if home_draft_find(app, g) >= 0 do continue
		i := hd_alloc(app, g)
		if i < 0 do break
		d := &app.home_drafts.d[i]
		txt := json_obj_str(o, "text", "")
		d.text_len = copy(d.text_buf[:], txt)
		ws_set(d.model_buf[:], &d.model_len, json_obj_str(o, "model", ""))
		d.worktree = json_obj_bool(o, "wt", false)
		ws_set(d.branch_buf[:], &d.branch_len, json_obj_str(o, "branch", ""))
		if atts, aok := o["attachments"].(json.Array); aok {
			for av in atts {
				if d.att_count >= HOME_DRAFT_MAX_ATTS do break
				if ap := json_val_str(av); len(ap) > 0 {
					ws_set(d.att_buf[d.att_count][:], &d.att_len[d.att_count], ap)
					d.att_count += 1
				}
			}
		}
	}
}

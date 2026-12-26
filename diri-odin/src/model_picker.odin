package diri

import "core:strings"

// ── The schedule editor's model popup ───────────────────────────────────────
// The composer's picker is model_line.odin, which takes its search from here.
//
// One list: every provider's models, a hairline between providers, and a search field on top that
// filters as you type. An agent with models of its own (OpenCode, Goose; acp_models.odin) has a
// chevron: a click on it or → slides its list in place, ← or the back row returns. Clicking the
// agent itself leaves the choice to the agent. Under the list, the chosen model's Intelligence
// slider (its reasoning levels).

PICKER_W         :: 300.0
PICKER_PAD       :: 6.0
PICKER_SEARCH_H  :: 36.0
PICKER_ROW       :: 30.0 // pitch; rows are PICKER_ROW - 2 tall
PICKER_GAP       :: 9.0  // hairline between providers
PICKER_MAX_LIST  :: 10 * PICKER_ROW + 2 * PICKER_GAP
PICKER_SLIDER_H  :: 36.0
PICKER_CHEVRON_W :: 32.0
PICKER_SL_INSET  :: 4.0 // handle travel stops this far from the track's ends
PICKER_SL_SLOP   :: 8.0 // the track takes presses this far above and below it

// Motion: opens on the fast tier, closes one quicker; the slider moves on the moderate tier.
PICKER_SLIDE_S  :: 0.16
PICKER_KNOB_S   :: 0.16
PICKER_BUBBLE_S :: 0.08
PICKER_BUBBLE_DELAY :: 0.1

Picker_Row_Kind :: enum u8 {Model, Note, Sub, Back, Update, Cli_Default, Chosen, More} // Update: codex_update.odin; More: shows or hides the models a CLI keeps apart (Model_Spec.more); Cli_Default: agent_defaults.odin; Chosen: the model in use, when the list hasn't got it

Picker_Row :: struct {
	kind: Picker_Row_Kind,
	mi:   int,            // catalog index: the model, or the agent of a Sub / Back row
	prov: Agent_Provider, // Note
	sub:  Acp_Model,
	y:    f32,            // top, in list content
	gap:  bool,           // first of a provider's rows, under a hairline
	mask: u64,            // letters of its name the search matched (first 64 bytes)
	score: int,           // search rank, higher first
	old:  bool,           // a newer version of the same model is listed (model_line.odin)
}

Model_Picker :: struct {
	query:         [48]u8,
	qn:            int,
	field:         Text_Field,
	serial:        i64,
	search_text_x: f32,
	search_pt:     f32,
	search_drag:   bool,
	ime:           [4]f32,
	agent:         string, // "" = every model; else the agent whose models are shown (catalog memory)
	more:          bool,   // "More models" is open
	at:            int,    // highlighted row, -1 = none
	scroll:        f32,
	reveal:        bool,   // bring `at` into view on the next frame
	hover:         Fluid_Hover,
	slide:         Spring, // the list sliding in after entering or leaving an agent: 0 → 1
	slide_dir:     f32,
	// Intelligence slider
	knob:          Spring, // handle, 0..1 along the track
	knob_set:      bool,
	pressed:       bool,
	hover_k:       int, // step under the pointer, -1 = none
	hover_in:      f32, // seconds the pointer has been over the track
	bubble:        Spring,
	mx, my:        f32,
	// Scoped mode (e.g. schedule editor): local model & effort, never mutating ~/.diri-odin/effort.json
	scoped:        bool,
	sel_id_buf:    [160]u8,
	sel_id_len:    int,
	local_effort:  Effort_Level,
}
g_picker := Model_Picker{at = -1, hover_k = -1}

@(private = "file")
picker_field :: proc() -> ^Text_Field {
	p := &g_picker
	if len(p.field.ext) == 0 do p.field.ext = p.query[:]
	return &p.field
}

model_picker_field :: proc() -> (f: ^Text_Field, ctx_key: i64) {
	return picker_field(), g_picker.serial
}

@(private = "file")
picker_query :: proc() -> string {
	return field_str(picker_field())
}

// Re-syncs the filtered list after the search field changed (typing, backspace, paste, cut, undo).
model_picker_after_edit :: proc(cat: []Model_Spec) {
	p := &g_picker
	f := picker_field()
	p.qn = f.len
	p.scroll = 0
	p.at = picker_next(cat, len(p.agent) > 0 ? 0 : -1, 1)
	if p.qn > 0 && p.at == 0 && len(p.agent) > 0 do p.at = -1
}

// It opens where the choice is: inside the agent when one of its own models runs.
model_picker_open :: proc(cat: []Model_Spec, sel_id: string) {
	p := &g_picker
	serial := p.serial + 1
	p^ = {at = -1, hover_k = -1, serial = serial}
	p.field.ext = p.query[:]
	p.slide = spring_init(1)
	base, sub := acp_model_split(sel_id)
	if i := model_index_by_id(sel_id); i >= 0 do p.more = cat[i].more
	if ai := model_index_by_id(base); ai >= 0 && len(sub) > 0 && len(acp_models_for(cat[ai].id)) > 0 do p.agent = cat[ai].id
	picker_highlight_selected(cat, sel_id)
}

// Opens the picker with its own local selection and effort (for schedules, without mutating the composer).
model_picker_open_scoped :: proc(cat: []Model_Spec, sel_id: string, effort: Effort_Level) {
	model_picker_open(cat, sel_id)
	p := &g_picker
	p.scoped = true
	p.sel_id_len = copy(p.sel_id_buf[:], sel_id)
	p.local_effort = effort
}

model_picker_scoped_effort :: proc() -> Effort_Level {
	return g_picker.local_effort
}

@(private = "file")
picker_sel_id :: proc() -> string {
	return g_picker.scoped ? string(g_picker.sel_id_buf[:g_picker.sel_id_len]) : model_selected_id()
}

@(private = "file")
picker_cur_effort :: proc(spec: Model_Spec) -> Effort_Level {
	if g_picker.scoped do return effort_clamp(spec, g_picker.local_effort)
	return effort_current(&g_app, spec)
}

@(private = "file")
picker_apply_effort :: proc(spec: Model_Spec, e: Effort_Level) {
	if g_picker.scoped {
		g_picker.local_effort = e
	} else {
		effort_pick(&g_app, spec, e)
	}
}

@(private = "file")
picker_highlight_selected :: proc(cat: []Model_Spec, sel_id: string) {
	p := &g_picker
	base, sub := acp_model_split(sel_id)
	p.at = -1
	for r, k in picker_rows(cat) {
		if p.at >= 0 do break
		if r.kind == .Model && cat[r.mi].id == sel_id do p.at = k
		if r.kind == .Sub && cat[r.mi].id == base && r.sub.id == sub do p.at = k
		if r.kind == .Cli_Default && model_cli_default_id(r.prov) == sel_id do p.at = k
	}
	if p.at < 0 do p.at = picker_next(cat, -1, 1)
	p.reveal = true
}

// Puts the highlight on `id`'s row (tests, and keyboard focus from outside).
model_picker_highlight :: proc(cat: []Model_Spec, id: string) {
	picker_highlight_selected(cat, id)
}

// The highlighted row's model, or "".
model_picker_highlighted :: proc(cat: []Model_Spec) -> string {
	rows := picker_rows(cat)
	if g_picker.at < 0 || g_picker.at >= len(rows) do return ""
	return picker_pick(cat, rows[g_picker.at])
}

// ── Rows ────────────────────────────────────────────────────────────────────

// ── Search ──────────────────────────────────────────────────────────────────
// Words match a name at a word start, anywhere in it, or as letters in order ("op55" finds Claude
// Opus 5.5); results are ranked, best first. A level at the end ("sonnet max") isn't part of the
// name: it is shown on the rows that have it, and picking one sets it too.

@(private = "file")
picker_level_word :: proc(w: string) -> (Effort_Level, bool) {
	switch w {
	case "default", "auto":   return .Default, true
	case "off", "none":       return .Off, true
	case "min", "minimal":    return .Minimal, true
	case "low":               return .Low, true
	case "med", "medium":     return .Medium, true
	case "high":              return .High, true
	case "xhigh", "extra":    return .XHigh, true
	case "max":                   return .Max, true
	case "ultra":                 return .Ultra, true
	case "persistent", "persist": return .Persistent, true
	}
	return .Default, false
}

@(private = "file")
picker_level_prefix :: proc(w: string) -> bool {
	lw := strings.to_lower(w, context.temp_allocator)
	for full in ([?]string{"default", "minimal", "low", "medium", "high", "xhigh", "extra", "max", "ultra", "persistent"}) do if strings.has_prefix(full, lw) do return true
	return false
}

// The query without a trailing level, and that level. A lone word is always a name.
picker_parse_query :: proc(q: string) -> (names: string, level: Effort_Level, has: bool) {
	t := strings.trim_space(q)
	low := strings.to_lower(t, context.temp_allocator)
	if strings.has_suffix(low, " extra high") do return strings.trim_space(t[:len(t) - len(" extra high")]), .XHigh, true
	i := strings.last_index_byte(t, ' ')
	if i < 0 do return t, .Default, false
	lv, ok := picker_level_word(low[i + 1:])
	if !ok do return t, .Default, false
	return strings.trim_space(t[:i]), lv, true
}

@(private = "file")
picker_alnum :: proc(c: u8) -> bool {return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c >= 0x80}

@(private = "file")
picker_mark :: proc(mask: ^u64, from, n: int) {
	for k in from ..< min(from + n, 64) do mask^ |= u64(1) << uint(k)
}

// How well one typed word fits `name` (0 = not at all), marking the letters it used.
picker_word_score :: proc(name, word: string, mask: ^u64) -> int {
	if len(word) == 0 do return 0
	ln := strings.to_lower(name, context.temp_allocator)
	lw := strings.to_lower(word, context.temp_allocator)
	any := -1
	for i := 0; i + len(lw) <= len(ln); i += 1 {
		if ln[i:i + len(lw)] != lw do continue
		if i == 0 || !picker_alnum(ln[i - 1]) {
			picker_mark(mask, i, len(lw))
			return i == 0 ? 4 : 3
		}
		if any < 0 do any = i
	}
	if any >= 0 {
		picker_mark(mask, any, len(lw))
		return 2
	}
	// Letters in order, starting at a word ("op55"), so scattered letters don't count.
	if len(lw) < 2 do return 0
	for st in 0 ..< len(ln) {
		if ln[st] != lw[0] || (st > 0 && picker_alnum(ln[st - 1])) do continue
		m: u64
		j := 0
		for i in st ..< len(ln) {
			if j < len(lw) && ln[i] == lw[j] {
				if i < 64 do m |= u64(1) << uint(i)
				j += 1
			}
		}
		if j < len(lw) do continue
		mask^ |= m
		return 1
	}
	return 0
}

// All words must fit the name or, failing that, the other names it goes by (provider, agent, ID).
picker_score :: proc(q, name: string, also: ..string) -> (score: int, mask: u64) {
	words := q
	for w in strings.split_iterator(&words, " ") {
		if len(w) == 0 do continue
		sc := picker_word_score(name, w, &mask)
		if sc == 0 {
			throw: u64
			for a in also do if picker_word_score(a, w, &throw) > 0 {sc = 1; break}
		}
		if sc == 0 do return 0, 0
		score += sc
	}
	return max(score, 1), mask
}

@(private = "file")
picker_push :: proc(out: ^[dynamic]Picker_Row, r: Picker_Row, y: ^f32) {
	rr := r
	if rr.gap && len(out) > 0 do y^ += PICKER_GAP
	else do rr.gap = false
	rr.y = y^
	append(out, rr)
	y^ += PICKER_ROW
}

// Up to three other models the last chats ran, newest first: the ones you'd switch to.
@(private = "file")
picker_recents :: proc(cat: []Model_Spec) -> (ids: [3]string, n: int) {
	if !g_app.client.has_state do return
	threads := g_app.client.state.threads[:]
	sel := model_selected_id()
	used := make([dynamic]^Store_Thread, 0, len(threads), context.temp_allocator)
	for &th in threads do if len(th.model_id) > 0 && th.model_id != sel && model_row_by_id(th.model_id) >= 0 do append(&used, &th)
	for _ in 0 ..< 3 {
		best := -1
		for th, k in used {
			seen := false
			for id in ids[:n] do if id == th.model_id do seen = true
			if !seen && (best < 0 || th.updated_at > used[best].updated_at) do best = k
		}
		if best < 0 do break
		ids[n] = used[best].model_id
		n += 1
	}
	return
}

@(private = "file")
picker_sub_by_id :: proc(agent, id: string) -> (Acp_Model, bool) {
	for m in acp_models_for(agent) do if m.id == id do return m, true
	return {}, false
}

picker_rows_for :: proc(cat: []Model_Spec, q_in: string, agent: string, more := false, acp := true) -> []Picker_Row {
	out := make([dynamic]Picker_Row, 0, len(cat) + 8, context.temp_allocator)
	y: f32 = 0
	q, _, _ := picker_parse_query(q_in)
	if len(agent) > 0 {
		if ai := model_index_by_id(agent); ai >= 0 {
			picker_push(&out, {kind = .Back, mi = ai}, &y)
			hits := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
			for m in acp_models_for(agent) {
				name, from := acp_model_name(m)
				if sc, mask := picker_score(q, name, from, m.id); len(q) == 0 || sc > 0 do append(&hits, Picker_Row{kind = .Sub, mi = ai, sub = m, mask = mask, score = sc})
			}
			if len(q) > 0 do picker_rank(hits[:])
			for h in hits do picker_push(&out, h, &y)
			return out[:]
		}
	}
	if len(q) > 0 {
		// Searching: one ranked list across every provider and the agents' own models.
		hits := make([dynamic]Picker_Row, 0, len(cat) + 16, context.temp_allocator)
		has_prov: [Agent_Provider]bool
		for m, i in cat {
			if m.provider != .Acp && !agent_defaults_enabled(m.provider) do continue
			if m.provider == .Acp && (!acp || !agent_defaults_acp_enabled(m.id)) do continue
			has_prov[m.provider] = true
			if sc, mask := picker_score(q, m.label, provider_name(m.provider), m.id, mln_name_text(mln_name(m))); sc > 0 do append(&hits, Picker_Row{kind = .Model, mi = i, mask = mask, score = sc})
			if m.provider != .Acp do continue
			for s in acp_models_for(m.id) {
				name, from := acp_model_name(s)
				if sc, mask := picker_score(q, name, m.label, from, s.id); sc > 0 do append(&hits, Picker_Row{kind = .Sub, mi = i, sub = s, mask = mask, score = sc})
			}
		}
		for prov in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
			if !has_prov[prov] || !agent_defaults_enabled(prov) do continue
			ds := model_cli_default_spec(prov)
			if sc, mask := picker_score(q, ds.label, provider_name(prov), "default", "cli", ds.id); sc > 0 {
				append(&hits, Picker_Row{kind = .Cli_Default, prov = prov, mask = mask, score = sc})
			}
		}
		// "sonnet hi" on the way to "sonnet high": the half-typed level doesn't empty the list.
		if len(hits) == 0 {
			if i := strings.last_index_byte(q, ' '); i > 0 && picker_level_prefix(q[i + 1:]) do return picker_rows_for(cat, q[:i], agent, acp = acp)
		}
		picker_rank(hits[:])
		for h in hits do picker_push(&out, h, &y)
		return out[:]
	}
	// The models the last chats ran, above the full list.
	if rec, n := picker_recents(cat); n > 0 {
		for id in rec[:n] {
			base, sub := acp_model_split(id)
			mi := model_index_by_id(base)
			if mi < 0 do continue
			if cat[mi].provider != .Acp && !agent_defaults_enabled(cat[mi].provider) do continue
			if cat[mi].provider == .Acp && !agent_defaults_acp_enabled(cat[mi].id) do continue
			if len(sub) == 0 {
				picker_push(&out, {kind = .Model, mi = mi}, &y)
			} else if s, ok := picker_sub_by_id(cat[mi].id, sub); ok {
				picker_push(&out, {kind = .Sub, mi = mi, sub = s}, &y)
			}
		}
	}
	for prov in Agent_Provider {
		if prov != .Acp && !agent_defaults_enabled(prov) do continue
		first := true
		has, has_more := false, false
		for m, i in cat {
			if m.provider != prov do continue
			if m.more {
				has_more = true
				continue
			}
			if prov == .Acp && !agent_defaults_acp_enabled(m.id) do continue
			has = true
			picker_push(&out, {kind = .Model, mi = i, gap = first}, &y)
			first = false
		}
		if !has && !has_more && prov != .Acp {
			st := model_provider_status(prov)
			if prov == .Grok && st == .Empty {
				// CLI installed (e.g. before sign-in): still allow picking Grok Build (default).
				picker_push(&out, {kind = .Cli_Default, prov = prov, gap = true}, &y)
			} else if !(prov == .Grok && (st == .Unavailable || st == .Unknown)) {
				if note := model_provider_note(prov, st); len(note) > 0 do picker_push(&out, {kind = .Note, prov = prov, gap = true}, &y)
			}
		}
		// A newer Codex is out: its models may be missing until it's updated.
		if prov == .Codex && codex_update_row_shown() do picker_push(&out, {kind = .Update, prov = prov}, &y)
		if (has || has_more) && prov != .Acp do picker_push(&out, {kind = .Cli_Default, prov = prov}, &y)
		if has_more {
			picker_push(&out, {kind = .More, prov = prov}, &y)
			if more do for m, i in cat do if m.provider == prov && m.more do picker_push(&out, {kind = .Model, mi = i}, &y)
		}
	}
	return out[:]
}

// Best first; equal scores keep the catalog's order (insertion sort: a few dozen rows).
@(private = "file")
picker_rank :: proc(rows: []Picker_Row) {
	for i in 1 ..< len(rows) {
		r := rows[i]
		j := i
		for j > 0 && rows[j - 1].score < r.score {
			rows[j] = rows[j - 1]
			j -= 1
		}
		rows[j] = r
	}
}

@(private = "file")
picker_rows :: proc(cat: []Model_Spec) -> []Picker_Row {
	p := &g_picker
	if len(p.agent) > 0 && model_index_by_id(p.agent) < 0 do p.agent = ""
	return picker_rows_for(cat, picker_query(), p.agent, p.more)
}

@(private = "file")
picker_content_h :: proc(rows: []Picker_Row) -> f32 {
	if len(rows) == 0 do return PICKER_ROW
	return rows[len(rows) - 1].y + PICKER_ROW
}

picker_selectable :: proc(r: Picker_Row) -> bool {return (r.kind != .Note || model_can_sign_in(r.prov)) && !(r.kind == .Update && g_codex_update.state == .Running)}

@(private = "file")
picker_next :: proc(cat: []Model_Spec, from, dir: int) -> int {
	rows := picker_rows(cat)
	for k := from + dir; k >= 0 && k < len(rows); k += dir do if picker_selectable(rows[k]) do return k
	return from
}

@(private = "file")
picker_has_subs :: proc(cat: []Model_Spec, r: Picker_Row) -> bool {
	return r.kind == .Model && cat[r.mi].provider == .Acp && len(acp_models_for(cat[r.mi].id)) > 0
}

// The kinds of the rows shown, and each row's provider (tests).
picker_kinds_test :: proc(cat: []Model_Spec) -> []Picker_Row {return picker_rows(cat)}

// Catalog indices of the Model rows shown (tests).
picker_rows_test :: proc(cat: []Model_Spec) -> []int {
	out := make([dynamic]int, 0, 16, context.temp_allocator)
	for r in picker_rows(cat) do if r.kind == .Model do append(&out, r.mi)
	return out[:]
}

// ── Layout ──────────────────────────────────────────────────────────────────

// The chosen model's footer: the slider's steps, and whether Code Mode shows.
@(private = "file")
picker_footer :: proc(cat: []Model_Spec, efforts: bool) -> (spec: Model_Spec, steps: int, opts: [16]Effort_Level) {
	if !efforts do return
	sel := picker_sel_id()
	if i := model_index_by_id(sel); i >= 0 && i < len(cat) {
		spec = cat[i]
		if spec.provider == .Acp do spec.efforts = acp_model_efforts(spec.id)
	} else if prov, ok := model_cli_default_provider(sel); ok {
		spec = model_cli_default_spec(prov)
	} else if strings.has_prefix(sel, ACP_MODEL_PREFIX) {
		spec = model_spec_by_id(sel)
	} else {
		return
	}
	steps = effort_options(spec, &opts)
	if steps < 2 do steps = 0 // one level isn't a choice
	return
}

@(private = "file")
picker_footer_h :: proc(cat: []Model_Spec, efforts: bool) -> f32 {
	_, steps, _ := picker_footer(cat, efforts)
	return steps > 0 ? PICKER_SLIDER_H + PICKER_PAD * 2 + 1 : 0
}

// efforts=false leaves the footer out (a schedule has no reasoning level of its own).
model_picker_size :: proc(cat: []Model_Spec, efforts := true) -> (w, h: f32) {
	list := picker_content_h(picker_rows_for(cat, "", "", g_picker.more))
	for m in cat do if m.provider == .Acp do list = max(list, f32(1 + len(acp_models_for(m.id))) * PICKER_ROW)
	return PICKER_W, PICKER_PAD * 3 + PICKER_SEARCH_H + min(list, PICKER_MAX_LIST) + picker_footer_h(cat, efforts)
}

@(private = "file")
picker_list_vp :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> Rect {
	top := popup.y + PICKER_PAD + PICKER_SEARCH_H + PICKER_PAD
	return Rect{popup.x, top, popup.w, max(0, popup.y + popup.h - PICKER_PAD - picker_footer_h(cat, efforts) - top)}
}

// The part of the list that scrolls: inside an agent its back row stays put above it.
@(private = "file")
picker_scroll_area :: proc(vp: Rect) -> (area: Rect, off: f32) {
	if len(g_picker.agent) == 0 do return vp, 0
	return Rect{vp.x, vp.y + PICKER_ROW, vp.w, max(0, vp.h - PICKER_ROW)}, PICKER_ROW
}

@(private = "file")
picker_row_rect :: proc(vp: Rect, r: Picker_Row) -> Rect {
	if r.kind == .Back do return Rect{vp.x + PICKER_PAD, vp.y, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
	area, off := picker_scroll_area(vp)
	return Rect{vp.x + PICKER_PAD, area.y + r.y - off - g_picker.scroll, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
}

// Whether (x, y) is on row `r` where it shows.
@(private = "file")
picker_row_hit :: proc(vp: Rect, r: Picker_Row, x, y: f32) -> bool {
	area, _ := picker_scroll_area(vp)
	return rect_contains(picker_row_rect(vp, r), x, y) && (r.kind == .Back || rect_contains(area, x, y))
}

@(private = "file")
picker_footer_top :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> f32 {
	return popup.y + popup.h - picker_footer_h(cat, efforts) + PICKER_PAD + 1
}

@(private = "file")
picker_slider_rect :: proc(popup: Rect, cat: []Model_Spec, efforts: bool) -> Rect {
	_, steps, _ := picker_footer(cat, efforts)
	if steps == 0 do return {}
	return Rect{popup.x + PICKER_PAD, picker_footer_top(popup, cat, efforts), popup.w - PICKER_PAD * 2, PICKER_SLIDER_H}
}

model_picker_slider_rect :: proc(popup: Rect, cat: []Model_Spec) -> Rect {return picker_slider_rect(popup, cat, true)}

@(private = "file")
picker_step_x :: proc(track: Rect, k, n: int) -> f32 {
	return track.x + PICKER_SL_INSET + f32(k) / f32(max(1, n - 1)) * (track.w - PICKER_SL_INSET * 2)
}

@(private = "file")
picker_frac_at :: proc(track: Rect, x: f32) -> f32 {
	return clamp((x - track.x - PICKER_SL_INSET) / max(1, track.w - PICKER_SL_INSET * 2), 0, 1)
}

@(private = "file")
picker_cur_step :: proc(spec: Model_Spec, opts: [16]Effort_Level, n: int) -> int {
	cur := picker_cur_effort(spec)
	if cur == .Default do cur = spec.default_effort
	for k in 0 ..< n do if opts[k] == cur do return k
	return 0
}

@(private = "file")
picker_slider_hit :: proc(track: Rect, x, y: f32) -> bool {
	return track.w > 0 && rect_contains(Rect{track.x, track.y - PICKER_SL_SLOP, track.w, track.h + PICKER_SL_SLOP * 2}, x, y)
}

// ── Input ───────────────────────────────────────────────────────────────────

@(private = "file")
picker_search_rect :: proc(popup: Rect) -> Rect {
	return Rect{popup.x + PICKER_PAD, popup.y + PICKER_PAD, popup.w - PICKER_PAD * 2, PICKER_SEARCH_H - 4}
}

@(private = "file")
picker_enter_agent :: proc(cat: []Model_Spec, mi: int) {
	p := &g_picker
	p.agent = cat[mi].id
	field_clear(picker_field())
	p.qn, p.scroll = 0, 0
	p.at = picker_next(cat, 0, 1) // first of its models
	_, cur := acp_model_split(model_selected_id())
	if base, _ := acp_model_split(model_selected_id()); base == p.agent {
		for r, k in picker_rows(cat) do if r.kind == .Sub && r.sub.id == cur do p.at = k
	}
	p.reveal = true
	p.slide, p.slide_dir = spring_init(0), 1
	p.slide.target = 1
	p.hover = {}
}

@(private = "file")
picker_leave_agent :: proc(cat: []Model_Spec) {
	p := &g_picker
	from := p.agent
	p.agent = ""
	field_clear(picker_field())
	p.qn, p.scroll = 0, 0
	for r, k in picker_rows(cat) do if r.kind == .Model && cat[r.mi].id == from do p.at = k
	p.reveal = true
	p.slide, p.slide_dir = spring_init(0), -1
	p.slide.target = 1
	p.hover = {}
}

picker_pick :: proc(cat: []Model_Spec, r: Picker_Row) -> string {
	switch r.kind {
	case .Model:       return cat[r.mi].id
	case .Sub:         return strings.concatenate({cat[r.mi].id, "/", r.sub.id}, context.temp_allocator)
	case .Cli_Default: return model_cli_default_id(r.prov)
	case .Chosen:      return mln_selected_id()
	case .Note, .Back, .Update, .More:
	}
	return ""
}

// The level typed after the names ("sonnet max"), when `m` has it.
@(private = "file")
picker_typed_level :: proc(m: Model_Spec) -> (Effort_Level, bool) {
	_, lv, has := picker_parse_query(picker_query())
	if !has || m.efforts == {} || (lv != .Default && lv not_in m.efforts) do return .Default, false
	return lv, true
}

// A pick; a typed level comes with it.
@(private = "file")
picker_take :: proc(cat: []Model_Spec, r: Picker_Row, efforts: bool) -> string {
	pick := picker_pick(cat, r)
	if efforts && (r.kind == .Model || r.kind == .Cli_Default || r.kind == .Sub) {
		spec: Model_Spec
		switch r.kind {
		case .Model:
			spec = cat[r.mi]
			if spec.provider == .Acp do spec.efforts = acp_model_efforts(spec.id)
		case .Cli_Default:
			spec = model_cli_default_spec(r.prov)
		case .Sub:
			spec = model_spec_by_id(pick)
		case .Note, .Back, .Update, .Chosen, .More:
		}
		if lv, ok := picker_typed_level(spec); ok do picker_apply_effort(spec, lv)
	}
	return pick
}

@(private = "file")
picker_step_effort :: proc(cat: []Model_Spec, efforts: bool, d: int) -> bool {
	spec, steps, opts := picker_footer(cat, efforts)
	if steps == 0 do return false
	k := clamp(picker_cur_step(spec, opts, steps) + d, 0, steps - 1)
	picker_apply_effort(spec, opts[k])
	return true
}

// The pointer moved: rows follow it, and a pressed slider or search selection is dragged.
model_picker_hover :: proc(popup: Rect, cat: []Model_Spec, x, y: f32, efforts := true) {
	p := &g_picker
	p.mx, p.my = x, y
	if p.search_drag {
		f := picker_field()
		pt := p.search_pt > 0 ? p.search_pt : 13.0
		anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
		pointer_select(f, anchor, ff_text_index(field_str(f), x - p.search_text_x, pt))
		return
	}
	track := picker_slider_rect(popup, cat, efforts)
	if p.pressed {
		spec, steps, opts := picker_footer(cat, efforts)
		if steps == 0 {p.pressed = false; return}
		t := picker_frac_at(track, x)
		p.knob = spring_init(t)
		k := int(t * f32(steps - 1) + 0.5)
		if opts[k] != opts[picker_cur_step(spec, opts, steps)] do picker_apply_effort(spec, opts[k])
		return
	}
	p.hover_k = -1
	if picker_slider_hit(track, x, y) {
		_, steps, _ := picker_footer(cat, efforts)
		p.hover_k = int(picker_frac_at(track, x) * f32(steps - 1) + 0.5)
		return
	}
	vp := picker_list_vp(popup, cat, efforts)
	if !rect_contains(vp, x, y) do return
	for r, k in picker_rows(cat) do if picker_selectable(r) && picker_row_hit(vp, r, x, y) do p.at = k
}

model_picker_release :: proc() {
	p := &g_picker
	if p.search_drag {
		f := picker_field()
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
		p.search_drag = false
	}
	p.pressed = false
}

// A press inside the popup. `pick` is a model to run with; used=false: it wasn't the picker's.
model_picker_click :: proc(popup: Rect, cat: []Model_Spec, x, y: f32, efforts := true, clicks := 1, mods: u32 = 0) -> (pick: string, used: bool) {
	p := &g_picker
	if !rect_contains(popup, x, y) do return "", false
	if sr := picker_search_rect(popup); rect_contains(sr, x, y) {
		f := picker_field()
		if f.marked_len == 0 && f.len > 0 {
			pt := p.search_pt > 0 ? p.search_pt : 13.0
			tx := p.search_text_x > 0 ? p.search_text_x : sr.x + 28
			at := ff_text_index(field_str(f), x - tx, pt)
			if clicks >= 2 {
				lo, hi := text_unit_range(field_str(f), at, clicks)
				pointer_select(f, lo, hi)
				p.search_drag = false
			} else {
				anchor := at
				if (mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
				pointer_select(f, anchor, at)
				if anchor == at do f.sel_anchor = at
				p.search_drag = true
			}
		}
		return "", true
	}
	track := picker_slider_rect(popup, cat, efforts)
	if picker_slider_hit(track, x, y) {
		spec, steps, opts := picker_footer(cat, efforts)
		k := int(picker_frac_at(track, x) * f32(steps - 1) + 0.5)
		picker_apply_effort(spec, opts[k])
		p.pressed = true
		p.knob.target = picker_frac_at(track, x)
		return "", true
	}
	vp := picker_list_vp(popup, cat, efforts)
	if !rect_contains(vp, x, y) do return "", true
	for r, k in picker_rows(cat) {
		rr := picker_row_rect(vp, r)
		if !picker_selectable(r) || !picker_row_hit(vp, r, x, y) do continue
		p.at = k
		if r.kind == .Back {
			picker_leave_agent(cat)
			return "", true
		}
		if r.kind == .Update {
			codex_update_start() // the menu stays open to show it
			return "", true
		}
		if r.kind == .Note {
			model_sign_in(&g_app, r.prov)
			return "", true
		}
		if r.kind == .More {
			p.more = !p.more
			p.reveal = true
			return "", true
		}
		if picker_has_subs(cat, r) && x >= rr.x + rr.w - PICKER_CHEVRON_W {
			picker_enter_agent(cat, r.mi)
			return "", true
		}
		return picker_take(cat, r, efforts), true
	}
	return "", true
}

// The list moves under a pointer at (x, y): the row now there is the one a click would pick, so it is
// the one highlighted.
model_picker_wheel :: proc(popup: Rect, cat: []Model_Spec, x, y, dy: f32, efforts := true) {
	g_picker.scroll -= dy
	picker_clamp(popup, cat, efforts, false)
	if !g_picker.pressed do model_picker_hover(popup, cat, x, y, efforts)
}

@(private = "file")
picker_clamp :: proc(popup: Rect, cat: []Model_Spec, efforts, reveal: bool) {
	p := &g_picker
	rows := picker_rows(cat)
	area, off := picker_scroll_area(picker_list_vp(popup, cat, efforts))
	if reveal && p.at >= 0 && p.at < len(rows) && rows[p.at].kind != .Back {
		// Clear of the scroll fades, unless it's the first or last row.
		m := min(f32(PICKER_ROW), area.h * 0.25)
		y := rows[p.at].y - off
		top := y - (rows[p.at].gap ? PICKER_GAP : 0)
		p.scroll = clamp(p.scroll, y + PICKER_ROW + m - area.h, top - m)
	}
	p.scroll = clamp(p.scroll, 0, max(0, picker_content_h(rows) - off - area.h))
}

// Keys and text while the picker is open. used=false: not the picker's (Escape with nothing typed
// closes it). `pick` is a model to run with.
model_picker_event :: proc(popup: Rect, cat: []Model_Spec, ev_in: Event, efforts := true) -> (pick: string, used: bool) {
	ev := ev_in
	p := &g_picker
	f := picker_field()
	h := field_history_for(f, p.serial)
	if ev.kind == .IME_Marked {
		_ = field_handle_event(f, ev)
		return "", true
	}
	if ev.kind == .Text {
		text := string(ev.text[:ev.text_len])
		if f.len == 0 && f.marked_len == 0 && text == " " do return "", false
		field_history_sync(h, g_app.elapsed_sec)
		if field_handle_event(f, ev) do model_picker_after_edit(cat)
		return "", true
	}
	if ev.kind != .Key_Down do return "", false
	if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Escape) do return "", true

	has_cmd := (ev.mods & MOD_CMD) != 0
	has_alt := (ev.mods & MOD_ALT) != 0
	has_ctrl := (ev.mods & MOD_CTRL) != 0
	has_shift := (ev.mods & MOD_SHIFT) != 0

	// ⌘A/⌘C/⌘X/⌘V/⌘Z/⌘⇧Z work even when callers invoke model_picker_event directly (e.g. schedule editor).
	if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
		field_history_sync(h, g_app.elapsed_sec)
		_, changed := edit_field_apply(f, cmd, false, h, g_app.elapsed_sec)
		if changed {
			field_history_sync(h, g_app.elapsed_sec)
			model_picker_after_edit(cat)
			picker_clamp(popup, cat, efforts, true)
		}
		return "", true
	}

	// Native macOS Emacs/Cocoa Ctrl bindings (Ctrl+A/E/B/F/W/U/K/D).
	if has_ctrl && !has_cmd && !has_alt {
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		if field_handle_event(f, ev) {
			if field_str(f) != before {
				model_picker_after_edit(cat)
				picker_clamp(popup, cat, efforts, true)
			}
			return "", true
		}
		return "", false
	}
	if has_ctrl do return "", false

	rows := picker_rows(cat)
	cur: Picker_Row
	has := p.at >= 0 && p.at < len(rows)
	if has do cur = rows[p.at]

	#partial switch ev.key {
	case .Down, .Up:
		if has_cmd || has_alt do return "", false
		p.at = picker_next(cat, has ? p.at : -1, ev.key == .Down ? 1 : -1)
		if !has && ev.key == .Up do p.at = picker_next(cat, len(rows), -1)
	case .Right:
		if has_cmd && has_alt do return "", false
		if f.len > 0 || has_shift || has_cmd || has_alt {
			_ = field_handle_event(f, ev)
			return "", true
		}
		if has && picker_has_subs(cat, cur) do picker_enter_agent(cat, cur.mi)
		else if has && cur.kind == .More && !p.more do p.more = true
		else if !picker_step_effort(cat, efforts, 1) do return "", false
	case .Left:
		if has_cmd && has_alt do return "", false
		if f.len > 0 || has_shift || has_cmd || has_alt {
			_ = field_handle_event(f, ev)
			return "", true
		}
		if len(p.agent) > 0 do picker_leave_agent(cat)
		else if has && cur.kind == .More && p.more do p.more = false
		else if !picker_step_effort(cat, efforts, -1) do return "", false
	case .Home, .End:
		if f.len > 0 {
			_ = field_handle_event(f, ev)
			return "", true
		}
		return "", false
	case .Backspace:
		if f.len == 0 && !has_cmd && !has_alt {
			if len(p.agent) == 0 do return "", false
			picker_leave_agent(cat)
			break
		}
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_handle_event(f, ev)
		if field_str(f) != before do model_picker_after_edit(cat)
	case .Delete:
		if f.len == 0 do return "", true
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_handle_event(f, ev)
		if field_str(f) != before do model_picker_after_edit(cat)
	case .Escape:
		if has_cmd || has_alt do return "", false
		if f.len == 0 && f.marked_len == 0 do return "", false
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_delete_range(f, 0, f.len)
		f.marked_len = 0
		model_picker_after_edit(cat)
	case .Space:
		if has_cmd || has_alt do return "", false
		return "", f.len > 0 // arrives as text
	case .Enter:
		if has_cmd || has_alt do return "", false
		if !has do return "", true
		if cur.kind == .Back {
			picker_leave_agent(cat)
			break
		}
		if cur.kind == .Update {
			codex_update_start()
			break
		}
		if cur.kind == .Note {
			model_sign_in(&g_app, cur.prov)
			return "", true
		}
		if cur.kind == .More {
			p.more = !p.more
			break
		}
		return picker_take(cat, cur, efforts), true
	case:
		return "", false
	}
	picker_clamp(popup, cat, efforts, true)
	return "", true
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Fades and shifts what was drawn since `from`: the popup's entrance and exit, the agent list's slide.
@(private = "file")
picker_fade :: proc(dl: ^Draw_List, from: i32, alpha, dx, dy: f32) {
	if alpha >= 0.999 && dx == 0 && dy == 0 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= alpha
		q.border_a *= alpha
		q.x += dx
		q.y += dy
		if q.clip_w > 0 {
			q.clip_x += dx
			q.clip_y += dy
		}
		if q.fade_size > 0 {
			q.fade_y0 += dy
			q.fade_y1 += dy
		}
	}
}

// The picker's contents inside `popup`; efforts=false leaves the footer out.
draw_model_picker :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, sel_id: string, mx, my: f32, th: ^Theme, pt, dt: f32, efforts := true) -> (anim: bool) {
	p := &g_picker
	rows := picker_rows(cat)
	if p.reveal {
		picker_clamp(popup, cat, efforts, true)
		p.reveal = false
	} else do picker_clamp(popup, cat, efforts, false)

	// Search
	sr := picker_search_rect(popup)
	draw_ui_icon(dl, .Search_Md, sr.x + 14, sr.y + sr.h * 0.5, 13.0, th.text_muted)
	fr := Rect{sr.x + 28, sr.y, max(10, sr.w - 36), sr.h}
	p.search_pt = pt
	p.search_text_x = ff_line_draw(dl, fr, picker_field(), tr(g_app.locale, .Search_Models), true, th, &p.ime, pt)
	draw_rect(dl, Rect{popup.x, popup.y + PICKER_PAD + PICKER_SEARCH_H - 1, popup.w, 1}, th.border)

	// List
	vp := picker_list_vp(popup, cat, efforts)
	list_start := dl.count
	{
		area, off := picker_scroll_area(vp)
		hot := p.at >= 0 && p.at < len(rows)
		pinned := hot && rows[p.at].kind == .Back
		old := clip_push(dl, pinned ? vp : area)
		defer dl.clip = old
		hr: Rect
		if hot do hr = picker_row_rect(vp, rows[p.at])
		fluid_hover_target(&p.hover, hr, hot)
		anim |= fluid_hover_step(&p.hover, dt)
		draw_fluid_hover(dl, &p.hover, th.hover_fill, 8.0)
		base, cur_sub := acp_model_split(sel_id)
		if len(rows) > 0 && rows[0].kind == .Back {
			dl.clip = vp
			rr := picker_row_rect(vp, rows[0])
			draw_picker_row(dl, rr, cat, rows[0], p.at == 0, base, cur_sub, sel_id, mx, my, th, pt, efforts)
			draw_rect(dl, Rect{rr.x + 10, area.y - 1, rr.w - 20, 1}, th.border)
		}
		dl.clip = old
		_ = clip_push(dl, area)
		fade := scroll_fade_push(dl, area, p.scroll, picker_content_h(rows) - off)
		defer dl.fade = fade
		if len(rows) == 0 || (len(p.agent) > 0 && len(rows) == 1) {
			r := Rect{vp.x + PICKER_PAD, area.y - p.scroll, vp.w - PICKER_PAD * 2, PICKER_ROW - 2}
			draw_text_ellipsized(dl, tr(g_app.locale, .No_Matches), r.x + 10, r, r.w - 20, pt, th.text_muted, .Regular)
		}
		for r, k in rows {
			if r.kind == .Back do continue
			rr := picker_row_rect(vp, r)
			if r.gap do draw_rect(dl, Rect{rr.x + 10, rr.y - PICKER_GAP * 0.5 - 1, rr.w - 20, 1}, th.border)
			if rr.y + rr.h < area.y || rr.y > area.y + area.h do continue
			draw_picker_row(dl, rr, cat, r, k == p.at, base, cur_sub, sel_id, mx, my, th, pt, efforts)
		}
	}
	if p.slide.value < 0.999 {
		anim |= spring_step(&p.slide, dt, PICKER_SLIDE_S)
		picker_fade(dl, list_start, p.slide.value, (1 - p.slide.value) * 14 * p.slide_dir, 0)
	}

	if !efforts do return
	fh := picker_footer_h(cat, efforts)
	if fh <= 0 do return
	draw_rect(dl, Rect{popup.x, popup.y + popup.h - PICKER_PAD - fh + PICKER_PAD, popup.w, 1}, th.border)
	anim |= draw_picker_slider(dl, popup, cat, mx, my, th, pt, dt)
	return
}

@(private = "file")
draw_picker_row :: proc(dl: ^Draw_List, rr: Rect, cat: []Model_Spec, r: Picker_Row, hot: bool, base, cur_sub, sel_id: string, mx, my: f32, th: ^Theme, pt: f32, efforts: bool) {
	cy := rr.y + rr.h * 0.5
	lx := rr.x + 32
	right := rr.x + rr.w - 10
	switch r.kind {
	case .Note:
		logo := model_logo_for_provider(r.prov)
		c := th.text_muted
		c[3] *= 0.6
		draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, c)
		draw_text_ellipsized(dl, model_row_note(r.prov), lx, rr, right - lx, pt, !model_can_sign_in(r.prov) ? th.text_muted : hot ? th.text : th.text_secondary, .Regular)
	case .Update:
		label, action := codex_update_row_text(g_app.locale)
		running := g_codex_update.state == .Running
		draw_ui_icon(dl, .Refresh_Cw_01, rr.x + 17, cy, 12.0, hot && !running ? th.text : th.text_muted)
		if len(action) > 0 {
			aw := measure_text(action, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, action, right - aw, rr, aw, pt - 1.5, hot ? th.text : th.text_muted, .Regular)
			right -= aw + 10
		}
		draw_text_ellipsized(dl, label, lx, rr, max(0, right - lx), pt, running ? th.text_muted : hot ? th.text : th.text_secondary, .Regular)
	case .More:
		draw_ui_icon(dl, g_picker.more ? .Chevron_Down : .Chevron_Right, rr.x + 17, cy, 11.0, hot ? th.text : th.text_muted)
		draw_text_ellipsized(dl, tr(g_app.locale, g_picker.more ? .Fewer_Models : .More_Models), lx, rr, right - lx, pt, hot ? th.text : th.text_secondary, .Regular)
	case .Back:
		draw_ui_icon(dl, .Chevron_Left, rr.x + 17, cy, 12.0, hot ? th.text : th.text_secondary)
		draw_text_ellipsized(dl, cat[r.mi].label, lx, rr, right - lx, pt, th.text, .Medium)
	case .Model:
		m := cat[r.mi]
		if m.provider == .Acp do m.efforts = acp_model_efforts(m.id)
		chosen := m.id == sel_id || (m.id == base && len(cur_sub) > 0 && len(g_picker.agent) == 0)
		logo := m.provider == .Acp ? m.logo_id : model_logo_for_provider(m.provider)
		if logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot || chosen ? agent_logo_tint(logo, th) : th.text_muted)
		if picker_has_subs(cat, r) {
			on := hot && mx >= rr.x + rr.w - PICKER_CHEVRON_W && rect_contains(rr, mx, my)
			draw_ui_icon(dl, .Chevron_Right, rr.x + rr.w - 14, cy, 11.0, on ? th.text : th.text_muted)
			right -= 22
		}
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		// The level it runs at: the one typed after its name, else, on the highlighted row, its own.
		tag := ""
		strong := false
		if lv, ok := picker_typed_level(m); ok && efforts {
			tag, strong = effort_label(lv), true
		} else if hot && efforts && m.efforts != {} {
			if e := picker_cur_effort(m); e != .Default do tag = effort_label(e)
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		draw_picker_name(dl, m.label, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	case .Chosen: // the composer's only (model_line.odin)
	case .Cli_Default:
		m := model_cli_default_spec(r.prov)
		chosen := m.id == sel_id
		logo := model_logo_for_provider(r.prov)
		if logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot || chosen ? agent_logo_tint(logo, th) : th.text_muted)
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		tag := ""
		strong := false
		if lv, ok := picker_typed_level(m); ok && efforts {
			tag, strong = effort_label(lv), true
		} else if hot && efforts && m.efforts != {} {
			if e := picker_cur_effort(m); e != .Default do tag = effort_label(e)
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		draw_picker_name(dl, m.label, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	case .Sub:
		name, from := acp_model_name(r.sub)
		inside := len(g_picker.agent) > 0
		if !inside {
			from = cat[r.mi].label // a search result: whose model it is
			if logo := cat[r.mi].logo_id; logo != .None do draw_agent_logo(dl, logo, rr.x + 17, cy, 13.0, hot ? agent_logo_tint(logo, th) : th.text_muted)
		}
		chosen := base == cat[r.mi].id && r.sub.id == cur_sub
		if chosen {
			draw_check_icon(dl, right - 3, cy, th.text_secondary)
			right -= 20
		}
		// Effort tag: typed level after the name, or the current level on the highlighted row.
		sub_spec := Model_Spec{provider = .Acp, efforts = r.sub.efforts}
		tag := ""
		strong := false
		if lv, ok := picker_typed_level(sub_spec); ok && efforts {
			tag, strong = effort_label(lv), true
		} else if hot && efforts && r.sub.efforts != {} {
			if e := picker_cur_effort(sub_spec); e != .Default do tag = effort_label(e)
		}
		if len(tag) > 0 {
			tw := measure_text(tag, pt - 1.5, .Regular)
			draw_text_ellipsized(dl, tag, right - tw, rr, tw, pt - 1.5, strong ? th.text : th.text_muted, .Regular)
			right -= tw + 10
		}
		// Who serves it, when that isn't the agent itself.
		if len(from) > 0 && (!inside || !strings.equal_fold(from, cat[r.mi].label)) {
			fw := min(measure_text(from, pt - 1.5, .Regular), rr.w * 0.4)
			draw_text_ellipsized(dl, from, right - fw, rr, fw, pt - 1.5, th.text_muted, .Regular)
			right -= fw + 8
		}
		draw_picker_name(dl, name, r.mask, lx, rr, max(0, right - lx), pt, hot || chosen ? th.text : th.text_secondary, th)
	}
}

// A name with the letters the search matched drawn brighter.
draw_picker_name :: proc(dl: ^Draw_List, name: string, mask: u64, x: f32, rr: Rect, max_w, pt: f32, col: Color, th: ^Theme) {
	if mask == 0 || measure_text(name, pt, .Regular) > max_w {
		draw_text_ellipsized(dl, name, x, rr, max_w, pt, col, .Regular)
		return
	}
	dim := th.text_muted
	base := rr.y + rr.h * 0.5 + pt * 0.35
	i := 0
	for i < len(name) {
		hit := i < 64 && mask & (u64(1) << uint(i)) != 0
		j := i + 1
		for j < len(name) && (j < 64 && mask & (u64(1) << uint(j)) != 0) == hit do j += 1
		draw_text(dl, name[i:j], x + measure_text(name[:i], pt, .Regular), base, pt, hit ? th.text : dim, .Regular)
		i = j
	}
}

// Intelligence: the chosen model's reasoning levels on a track. Label left, level right, a thin
// handle where the fill ends; hovering previews a level with a bubble over it.
@(private = "file")
draw_picker_slider :: proc(dl: ^Draw_List, popup: Rect, cat: []Model_Spec, mx, my: f32, th: ^Theme, pt, dt: f32) -> (anim: bool) {
	p := &g_picker
	spec, steps, opts := picker_footer(cat, true)
	track := picker_slider_rect(popup, cat, true)
	if steps == 0 || track.w <= 0 do return
	k := picker_cur_step(spec, opts, steps)
	want := f32(k) / f32(steps - 1)
	if !p.knob_set {
		p.knob = spring_init(want)
		p.knob_set = true
	}
	if !p.pressed do p.knob.target = want // pressed: the press point, or the pointer while dragging
	anim |= spring_step(&p.knob, dt, PICKER_KNOB_S)
	hov := picker_slider_hit(track, mx, my) && p.hover_k >= 0
	if !hov do p.hover_k = -1
	rad: f32 = 10
	hx := track.x + PICKER_SL_INSET + p.knob.value * (track.w - PICKER_SL_INSET * 2)
	draw_rect(dl, track, th.hover_fill, rad)
	fill := th.hover_fill
	fill[3] *= 1.9
	fill_to :: proc(dl: ^Draw_List, track: Rect, x: f32, c: Color, rad: f32) {
		old := clip_push(dl, Rect{track.x, track.y, max(0, x - track.x), track.h})
		draw_rect(dl, Rect{track.x, track.y, x - track.x + rad * 2, track.h}, c, rad)
		dl.clip = old
	}
	if hov && !p.pressed && p.hover_k > k {
		pre := fill
		pre[3] *= 0.4
		fill_to(dl, track, track.x + track.w * f32(p.hover_k) / f32(steps - 1), pre, rad)
	}
	fill_to(dl, track, track.x + track.w * p.knob.value, fill, rad) // empty at the bottom level, full at the top

	label := "Intelligence"
	value := effort_label(opts[k])
	lw := draw_text_ellipsized(dl, label, track.x + 12, track, track.w * 0.5, pt, th.text_secondary, .Regular)
	vw := min(measure_text(value, pt, .Medium), track.w * 0.4)
	draw_text_ellipsized(dl, value, track.x + track.w - 12 - vw, track, vw, pt, th.text, .Medium)

	// Steps, while the pointer is on the track, where the words leave room for them.
	if hov || p.pressed do for s in 0 ..< steps {
		x := picker_step_x(track, s, steps)
		if s == k || x < track.x + 12 + lw + 8 || x > track.x + track.w - 12 - vw - 8 do continue
		d: f32 = s == p.hover_k ? 3.75 : 3
		c := th.text_muted
		c[3] *= s == p.hover_k ? 0.9 : 0.5
		draw_rect(dl, Rect{x - d * 0.5, track.y + track.h * 0.5 - d * 0.5, d, d}, c, d * 0.5)
	}

	// Handle
	inset: f32 = hov || p.pressed ? 7 : 8
	hc := th.text
	hc[3] = p.pressed ? 1.0 : hov ? 0.5 : 0.25
	// It gives way to the words when it reaches them (Default and the top level sit under them).
	l1, v0 := track.x + 12 + lw, track.x + track.w - 12 - vw
	gap := hx < l1 ? l1 - hx : hx > v0 ? hx - v0 : min(hx - l1, v0 - hx)
	if hx < l1 || hx > v0 do gap = 0
	hc[3] *= clamp((gap - 2) / 6, 0, 1)
	draw_rect(dl, Rect{hx - 1, track.y + inset, 2, track.h - inset * 2}, hc, 1)

	// Bubble: the level a click gives, after a short rest over the track; not while pressing.
	if hov && !p.pressed do p.hover_in += dt
	else do p.hover_in = 0
	if hov && !p.pressed && p.hover_in < PICKER_BUBBLE_DELAY do anim = true
	p.bubble.target = hov && !p.pressed && p.hover_in >= PICKER_BUBBLE_DELAY ? 1 : 0
	anim |= spring_step(&p.bubble, dt, p.bubble.target > 0 ? PICKER_BUBBLE_S : PICKER_BUBBLE_S * 0.75)
	if p.bubble.value > 0.01 && p.hover_k >= 0 {
		text := effort_label(opts[p.hover_k])
		if note := effort_usage_note(spec, opts[p.hover_k]); len(note) > 0 do text = note
		bpt: f32 = 12
		bw := measure_text(text, bpt, .Medium) + 16
		bh: f32 = 24
		bx := clamp(picker_step_x(track, p.hover_k, steps) - bw * 0.5, popup.x + 4, popup.x + popup.w - 4 - bw)
		by := track.y - 8 - bh + (1 - p.bubble.value) * 4
		start := dl.count
		br := Rect{bx, by, bw, bh}
		draw_rect(dl, br, th.primary_bg, 7)
		draw_text_ellipsized(dl, text, bx + 8, br, bw - 16, bpt, th.primary_fg, .Medium)
		picker_fade(dl, start, p.bubble.value, 0, 0)
	}
	return
}


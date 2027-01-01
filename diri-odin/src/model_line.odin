package diri

import "core:math"
import "core:strconv"
import "core:strings"

// ── The composer's model picker ─────────────────────────────────────────────
// No panel: the composer's model name is the control. Pressing it blurs the page and the provider's
// other names rise above it, while the name itself stays where it was, under the pointer. The other
// providers' logos stand to its right, each with its models above it. Typing searches all of them.
//
// A model's level is a word after its name. On the highlighted name a line opens between the two: a
// click anywhere on it takes that model at that level, and the press can be dragged. The word stands
// past the line, so no level's name moves it or needs room kept for it. Claude's Ultracode and Fast,
// and Codex's Persistent and speed, stand past the longest of those words (claude_modes.odin,
// codex_modes.odin). A Persistent level isn't one more
// step up: it is a circle at the end that the line doesn't reach.
//
// The composer's own model keeps its line while other names are looked at, dimmed: the logos stand past
// it and can't close up under the pointer, and without it there would be a hole.
//
// Looking changes nothing. What was already under the pointer when something opened stays as it was
// until the pointer moves (`seed`), and what it crosses on its way somewhere stays quiet (`mln_aiming`).
//
// Schedules choose theirs in a popup (model_picker.odin), which has the search this uses.

MLN_PT        :: f32(13)
MLN_ROW       :: f32(32)
MLN_ROWS_MAX  :: 11
MLN_STEP      :: f32(36) // between logos
MLN_MARK_R    :: f32(12) // half the room a logo has
MLN_LOGO      :: f32(14)
MLN_CELL      :: f32(24) // one level on the line
MLN_CELL_MIN  :: f32(13)
MLN_STEP_MIN  :: f32(28)
MLN_NAME_MIN  :: f32(60)
MLN_NAME_ROW  :: f32(80) // a listed name is cut to this before its levels go
MLN_REST      :: f32(0.45) // the composer's own line while another name is looked at
MLN_REST_SKIN :: f32(0.90) // on a skin's plain grounds 0.45 is too faint to read
MLN_WORD_W    :: f32(70) // the most a level's name takes
MLN_NAME_MAX  :: f32(280)
MLN_TABS      :: 16
MLN_AIM_S     :: 0.12    // how far back the pointer's direction is taken
MLN_HOLD_S    :: 0.11    // a crossed target waits this long for the pointer to stop
MLN_SEED      :: f32(5)
MLN_OPEN_S    :: f32(0.19)
MLN_CLOSE_S   :: f32(0.10)
MLN_GLOW_S    :: f32(0.09) // the highlight, from one name to the next
MLN_FLY_S     :: f32(0.22) // a name taken, on its way to the composer

Mln_Tab :: struct {
	key:   string, // a provider's name, or an agent's ID (catalog memory)
	label: string,
	logo:  Logo_Kind,
}

Mln_Held :: enum u8 {None, Tab, Row}

Model_Line :: struct {
	side:     bool,   // it is the side chat's (side_chat.odin), not the composer's
	note:     bool,   // with `side`: it is the note's, asking about a to-do (notes_chat.odin)
	open:     Spring,
	shown:    bool,   // drawn last frame; the close fades this one out
	tab:      string,
	at:       int,    // highlighted row, 0 at the bottom; -1 = none
	wordless: bool,   // a row gave its level's word to Ultracode or Fast: so it stays while open (mln_row_geo)
	scroll:   f32,
	reveal:   bool,
	more:         bool,   // "More models" is open
	query:        [48]u8,
	qn:           int,
	field:        Text_Field,
	serial:       i64,
	query_text_x: f32,
	query_drag:   bool,
	ime:          [4]f32,
	swap:         Spring, // another provider's names coming in
	look:     int,    // level under the pointer on the highlighted row, -1 = none
	pend:     Effort_Level, // ← → on a row that isn't the chosen one: taken with it
	has_pend: bool,
	drag:     bool,   // along the highlighted row's line
	carry:    bool,   // the press that opened it is still down
	seed:     [2]f32,
	seeded:   bool,
	trail:    [24]struct {x, y: f32, t: f64},
	trail_n:  int,
	held:     Mln_Held,
	held_tab: string,
	held_row: int,
	held_at:  f64,
	trigger:  Rect,
	sheet:    Rect, // the pane, as far as the window shows it
	glow:     Spring, // the highlight, in rows: it passes over the names between
	fly:      Mln_Fly,
}

// A name just taken: the list stays as it was while it fades, and the name goes down to the composer.
Mln_Fly :: struct {
	on:     bool,
	go:     Spring, // 1 on its row, 0 in the composer
	k:      int,
	word:   f32, // how far past the name the line had its level
	over:   bool, // its name stood right above the composer's: it goes all the way. Else it only settles there.
	l:      struct {x, y0, scroll: f32, vp: Rect, own: bool},
	keys:   [MLN_TABS]string, // the logos, where they were
	xs:     [MLN_TABS]f32,
	n:      int,
	was:    [64]u8, // what the composer said, when it wasn't one of the names
	was_n:  int,
}

g_mln := Model_Line{at = -1, look = -1}

@(private = "file")
mln_field :: proc() -> ^Text_Field {
	p := &g_mln
	if len(p.field.ext) == 0 do p.field.ext = p.query[:]
	return &p.field
}

// The chat it chooses for: the open one (nil = a new one), or the side chat's or the note's own settings.
mln_thread :: proc() -> ^Store_Thread {
	if g_mln.note do return &g_note_chat.own
	return g_mln.side ? side_settings() : app_active_store_thread(&g_app)
}

mln_selected_id :: proc() -> string {
	if g_mln.note do return note_chat_model()
	return g_mln.side ? side_model_id() : model_selected_id()
}

@(private = "file")
mln_current :: proc() -> Model_Spec {
	return model_spec_by_id(mln_selected_id())
}

@(private = "file")
mln_level_pick :: proc(spec: Model_Spec, e: Effort_Level) {
	if g_mln.note do chat_effort_put(&g_note_chat.own.efforts, spec.id, e)
	else if g_mln.side do side_effort_pick(spec, e)
	else do effort_pick(&g_app, spec, e)
}

// A model it was asked for.
model_line_take :: proc(app: ^App_State, id: string) {
	if g_mln.note do note_chat_model_take(id)
	else if g_mln.side do side_model_pick(id)
	else do select_model_id(app, id)
}

model_line_field :: proc() -> (f: ^Text_Field, ctx_key: i64) {
	return mln_field(), g_mln.serial
}

@(private = "file")
mln_query :: proc() -> string {
	return field_str(mln_field())
}

// Re-syncs the filtered list after the search field changed (typing, backspace, paste, cut, undo).
model_line_after_edit :: proc(cat: []Model_Spec) {
	p := &g_mln
	p.qn = mln_field().len
	mln_query_changed(cat)
}

// ── Levels ──────────────────────────────────────────────────────────────────

// The levels `spec` can run at, low to high; none when there is nothing to choose.
mln_steps :: proc(spec: Model_Spec) -> (opts: [16]Effort_Level, n: int) {
	n = effort_options(spec, &opts)
	if n < 2 do n = 0
	return
}

// The level `th` runs `spec` at; no chat = a new one.
mln_level_in :: proc(th: ^Store_Thread, spec: Model_Spec) -> Effort_Level {
	e := chat_effort(th, spec) // chat_effort.odin
	return e == .Default ? spec.default_effort : e
}

// The same for the composer in use.
mln_saved :: proc(spec: Model_Spec) -> Effort_Level {
	return mln_level_in(mln_thread(), spec)
}

mln_step_of :: proc(opts: [16]Effort_Level, n: int, e: Effort_Level) -> int {
	for k in 0 ..< n do if opts[k] == e do return k
	return 0
}

mln_line_w :: proc(n: int, cell: f32) -> f32 {
	return f32(n) * cell
}

@(private = "file")
mln_stop_x :: proc(line: Rect, k: int, cell: f32) -> f32 {
	return line.x + (f32(k) + 0.5) * cell
}

mln_level_at :: proc(line: Rect, n: int, x: f32) -> int {
	return clamp(int((x - line.x) / (line.w / f32(n))), 0, n - 1)
}

// ── The composer's button ───────────────────────────────────────────────────

Model_Chip :: struct {
	spec: Model_Spec,
	level: Effort_Level, // the one its chat runs at
	code: bool, // Code Mode is on: said after the name
	modes: Mln_Modes, // the ones it runs with: said after the level
	live: bool, // the composer in use
	side: bool, // the side chat's (side_chat.odin)
	need: Chip_Need, // its agent can't answer yet: says what to do instead (chip_need.odin)
	badge: Account_Badge, // whose account answers, with two to tell apart (account_badge.odin)
}

// Where its words start, from its left edge.
chip_label_x :: proc(c: Model_Chip) -> f32 {return COMPOSER_CHIP_LABEL_X + (c.badge.on ? ACCT_LABEL_MORE : 0)}

// The same in the picker, for the model that is chosen now.
mln_label_x :: proc() -> f32 {return COMPOSER_CHIP_LABEL_X + (mln_badge().on ? ACCT_LABEL_MORE : 0)}

// The side chat and the note answer with their chat's account and say nothing about it.
@(private = "file")
mln_badge :: proc() -> Account_Badge {return g_mln.side ? {} : acct_live(&g_app)}

// Another provider's logo in the picker, with the account its models would run on.
@(private = "file")
mln_tab_badge :: proc(key: string) -> Account_Badge {
	if !g_mln.side do for p in Agent_Provider do if p != .Acp && provider_name(p) == key do return acct_badge(&g_app, p, app_active_store_thread(&g_app))
	return {}
}

// Code Mode stands right after the name, in the same place on and off: its braces come into room kept
// for them, so turning it on moves nothing.
@(private = "file")
MLN_CODE_GAP :: f32(7)

@(private = "file")
mln_code_w :: proc(short := false) -> f32 {return MLN_CODE_GAP + measure_text(short ? "{ }" : "{ Code Mode }", MLN_PT, .Regular)}

@(private = "file")
mln_draw_code :: proc(dl: ^Draw_List, name_end: f32, box: Rect, on: bool, col: Color, short := false) {
	x := name_end + MLN_CODE_GAP
	w := mln_code_w()
	if on || short do draw_text_centered_y(dl, short ? "{ }" : "{ Code Mode }", x, Rect{x, box.y, w, box.h}, MLN_PT, col, .Regular)
	else do draw_text_centered_y(dl, "Code Mode", x + measure_text("{ ", MLN_PT, .Regular), Rect{x, box.y, w, box.h}, MLN_PT, col, .Regular)
}

// Claude's only, and gone from a chat that started without it: it can't be turned on there.
@(private = "file")
mln_code_for :: proc(spec: Model_Spec) -> (shown, on, locked: bool) {
	if spec.provider != .Claude || g_mln.side do return
	on, locked = code_mode_current(&g_app)
	return on || !locked, on, locked
}

// Words after the level, bright when on and dim when off, so turning one on moves nothing: Claude's
// Ultracode and Fast, Codex's Persistent and its speed. A model has one provider's, never both.
Mln_Mode :: enum u8 {Ultracode, Fast, Persistent, Speed}
Mln_Modes :: bit_set[Mln_Mode; u8]

@(private = "file")
MLN_MODE_GAP :: f32(9)

// What it says now. The speed names the tier it is on, or the one a click turns on.
mln_mode_label :: proc(spec: Model_Spec, m: Mln_Mode) -> string {
	switch m {
	case .Ultracode:  return claude_mode_label(.Ultracode)
	case .Fast:       return claude_mode_label(.Fast)
	case .Persistent: return "Persistent"
	case .Speed:
		t, on := speed_for_spec(spec, mln_thread()) // codex_modes.odin
		if !on && len(spec.tiers) > 0 do t = spec.tiers[0]
		return t.name
	}
	return ""
}

// The room it keeps on a row: the speed's longest name, so another tier moves nothing.
@(private = "file")
mln_mode_room :: proc(spec: Model_Spec, m: Mln_Mode) -> f32 {
	return MLN_MODE_GAP + measure_text(m == .Speed ? speed_longest_name(spec) : mln_mode_label(spec, m), MLN_PT, .Regular)
}

@(private = "file")
mln_modes_w :: proc(spec: Model_Spec, offered: Mln_Modes) -> (w: f32) {
	for m in Mln_Mode do if m in offered do w += mln_mode_room(spec, m)
	return
}

mln_modes_for :: proc(spec: Model_Spec) -> (offered, on: Mln_Modes, off: Fast_Off) {
	if g_mln.note do return // those are the chat's to turn on, once it is there
	if g_mln.side { // it only answers: nothing to split between agents or to keep going
		if len(spec.tiers) > 0 {
			offered = {.Speed}
			if _, sp := speed_for_spec(spec, mln_thread()); sp do on = {.Speed}
		}
		return
	}
	#partial switch spec.provider {
	case .Claude:
		co := claude_modes_offered(spec)
		if co == {} do return
		con: Claude_Modes
		con, off = claude_modes_current(&g_app)
		for cm in Claude_Mode do if cm in co {
			m: Mln_Mode = cm == .Ultracode ? .Ultracode : .Fast
			offered += {m}
			if cm in con do on += {m}
		}
	case .Codex:
		if shown, p := codex_persistent_current(&g_app, spec); shown {
			offered += {.Persistent}
			if p do on += {.Persistent}
		}
		if len(spec.tiers) > 0 {
			offered += {.Speed}
			if _, sp := speed_for_spec(spec, mln_thread()); sp do on += {.Speed}
		}
	}
	return
}

@(private = "file")
mln_mode_toggle :: proc(spec: Model_Spec, m: Mln_Mode) {
	switch m {
	case .Ultracode:  claude_mode_toggle(&g_app, .Ultracode) // claude_modes.odin
	case .Fast:       claude_mode_toggle(&g_app, .Fast)
	case .Persistent: codex_persistent_toggle(&g_app)        // codex_modes.odin
	case .Speed:
		if g_mln.side do side_speed_cycle(spec) // side_chat.odin
		else do speed_cycle(&g_app, spec)
	}
}

mln_mode_tip :: proc(spec: Model_Spec, m: Mln_Mode, off: Fast_Off) -> string {
	switch m {
	case .Ultracode:  return claude_mode_tip(.Ultracode, off)
	case .Fast:       return claude_mode_tip(.Fast, off)
	case .Persistent: return "Keeps working until the task is done"
	case .Speed:
		t, on := speed_for_spec(spec, mln_thread())
		if !on && len(spec.tiers) > 0 do t = spec.tiers[0]
		return len(t.desc) > 0 ? t.desc : t.name
	}
	return ""
}

// In the composer only the ones that are on, without ticks.
@(private = "file")
mln_modes_said_w :: proc(spec: Model_Spec, on: Mln_Modes) -> (w: f32) {
	for m in Mln_Mode do if m in on do w += MLN_MODE_GAP + measure_text(mln_mode_label(spec, m), MLN_PT, .Regular)
	return
}

@(private = "file")
mln_draw_modes_said :: proc(dl: ^Draw_List, spec: Model_Spec, x0: f32, box: Rect, on: Mln_Modes, col: Color) {
	x := x0
	for m in Mln_Mode do if m in on {
		w := measure_text(mln_mode_label(spec, m), MLN_PT, .Regular)
		draw_text_centered_y(dl, mln_mode_label(spec, m), x + MLN_MODE_GAP, Rect{x, box.y, w + MLN_MODE_GAP, box.h}, MLN_PT, col, .Regular)
		x += MLN_MODE_GAP + w
	}
}

model_chip :: proc(spec: Model_Spec, live := false, side := false) -> Model_Chip {
	was := g_mln.side // the picker may be open for the other composer
	g_mln.side = side
	defer g_mln.side = was
	on := false
	modes: Mln_Modes
	if live && !side && spec.provider == .Claude do on, _ = code_mode_current(&g_app)
	if live do _, modes, _ = mln_modes_for(spec)
	spec := spec
	if t, fast := speed_for_spec(spec, mln_thread()); len(spec.tiers) > 0 do spec.speed = fast ? t.id : SPEED_STANDARD // rest_chip's chat is not the active one when this is drawn
	need := live && !side ? chip_need_for(&g_app, spec.provider) : Chip_Need.None
	badge: Account_Badge
	if live && !side && need == .None do badge = acct_badge(&g_app, spec.provider, app_active_store_thread(&g_app))
	return {spec = spec, level = mln_saved(spec), code = on, modes = modes, live = live, side = side, need = need, badge = badge}
}

@(private = "file")
mln_chip_level :: proc(c: Model_Chip) -> (opts: [16]Effort_Level, n, k: int) {
	opts, n = mln_steps(c.spec)
	k = mln_step_of(opts, n, c.level)
	return
}

// A model as the picker writes it: what sets it apart, then its version ("Opus 5.5", "Astra 6.3").
// The logo beside it already says whose it is.
Model_Name :: struct {name, ver: string}

MLN_VER_GAP :: f32(5)

mln_name :: proc(spec: Model_Spec) -> (n: Model_Name) {
	label := spec.label
	n.name = label
	if strings.has_suffix(label, " (default)") do return {label[:len(label) - 10], "default"}
	brand := ""
	#partial switch spec.provider {
	case .Claude: brand = "Claude"
	case .Codex:  brand = "GPT"
	case .Gemini: brand = "Gemini"
	case: return
	}
	rest := label
	if strings.has_prefix(label, brand) && len(label) > len(brand) && (label[len(brand)] == ' ' || label[len(brand)] == '-') do rest = label[len(brand) + 1:]
	else if spec.provider != .Claude do return // not one of the maker's own names
	note := "" // "Hydrogen (High)": said after the version
	if i := strings.last_index(rest, " ("); i > 0 && strings.has_suffix(rest, ")") do rest, note = rest[:i], rest[i:]
	words := strings.fields_proc(rest, proc(r: rune) -> bool {return r == ' ' || r == '-'}, context.temp_allocator)
	keep := make([dynamic]string, 0, len(words), context.temp_allocator)
	for w in words {
		if mln_is_version(w) {
			if len(n.ver) > 0 do return {name = label}
			n.ver = w
		} else do append(&keep, w)
	}
	if len(keep) == 0 do return {name = label} // "GPT-5.4": the number is the name
	n.name = strings.join(keep[:], " ", context.temp_allocator)
	if len(n.ver) == 0 do n.ver = mln_id_version(spec.id)
	if len(note) > 0 do n.ver = strings.concatenate({n.ver, len(n.ver) > 0 ? note : note[1:]}, context.temp_allocator)
	return
}

@(private = "file")
mln_is_version :: proc(w: string) -> bool {
	if len(w) == 0 || len(w) > 5 || w[0] < '0' || w[0] > '9' do return false
	for c in w do if c != '.' && (c < '0' || c > '9') do return false
	return true
}

// Some CLIs leave the version out of the name: "claude-opus-5-5" is 5.5. A date isn't a version.
@(private = "file")
mln_id_version :: proc(id: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	rest := id
	for w in strings.split_iterator(&rest, "-") {
		if mln_is_version(w) && len(w) <= 4 {
			if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '.')
			strings.write_string(&sb, w)
		} else if strings.builder_len(sb) > 0 do break
	}
	return strings.to_string(sb)
}

// Is version `a` newer than `b`? "6" is older than "6.1".
mln_newer :: proc(a, b: string) -> bool {
	x, y := a, b
	for len(x) > 0 || len(y) > 0 {
		i, j := 0, 0
		for c in strings.split_iterator(&x, ".") {i, _ = strconv.parse_int(strings.trim_right(c, "() ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"), 10); break}
		for c in strings.split_iterator(&y, ".") {j, _ = strconv.parse_int(strings.trim_right(c, "() ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"), 10); break}
		if i != j do return i > j // "4 (High)" reads as 4
	}
	return false
}

mln_name_text :: proc(n: Model_Name) -> string {
	return len(n.ver) > 0 ? strings.concatenate({n.name, " ", n.ver}, context.temp_allocator) : n.name
}

mln_text_w :: proc(n: Model_Name) -> f32 {
	return measure_text(n.name, MLN_PT, .Regular) + (len(n.ver) > 0 ? MLN_VER_GAP + measure_text(n.ver, MLN_PT, .Regular) : 0)
}

// What its text takes of `room`: what doesn't fit is left out, and leaves no hole.
model_chip_fit_w :: proc(c: Model_Chip, room: f32) -> f32 {
	w: f32
	if c.need != .None {
		_, w = chip_need_fit(c.spec.provider, c.need, room)
	} else {
		opts, n, k := mln_chip_level(c)
		word_w, code_w, modes_w, _ := mln_chip_parts(c, room, n > 0 ? measure_text(effort_label(opts[k]), MLN_PT, .Regular) + 9 : 0)
		rest := word_w + code_w + modes_w
		w = min(mln_text_w(mln_name(c.spec)), room - rest) + rest
	}
	return c.live && !c.side ? chip_eased_w(c.need, w) : w
}

// The composer's layout with this model in it.
composer_geom_chip :: proc(r: Rect, tier: Size_Tier, c: Model_Chip) -> Composer_Geom {
	armed := g_sched_ui.armed
	x := chip_label_x(c)
	return composer_geom(r, tier, model_chip_fit_w(c, composer_geom(r, tier, 0, armed, x).model_room), armed, x)
}

// The room its text takes in full.
model_chip_w :: proc(c: Model_Chip) -> f32 {
	if full, _ := chip_need_text(c.spec.provider, c.need); len(full) > 0 do return measure_text(full, MLN_PT, .Regular)
	w := mln_text_w(mln_name(c.spec)) + (c.code ? mln_code_w() : 0) + mln_modes_said_w(c.spec, c.modes)
	opts, n := mln_steps(c.spec)
	return n == 0 ? w : w + 9 + measure_text(effort_label(opts[mln_step_of(opts, n, c.level)]), MLN_PT, .Regular)
}

// The longest level's name.
@(private = "file")
mln_word_most :: proc(opts: [16]Effort_Level, n: int) -> (w: f32) {
	for k in 0 ..< n do w = max(w, measure_text(effort_label(opts[k]), MLN_PT, .Regular))
	return
}

// Does the level go beside the name? A long name may be cut for it, down to 70.
mln_word_fits :: proc(c: Model_Chip, room, word_w: f32) -> bool {
	full := mln_text_w(mln_name(c.spec))
	return room - word_w >= min(70, full - 1)
}

// What goes beside the name in `room`: its level first, then the modes that cost more, then Code Mode.
// Without room for both it says Ultracode alone: Fast alone would read as Ultracode being off. Codex's
// Persistent stays for the same reason.
@(private = "file")
mln_chip_parts :: proc(c: Model_Chip, room, level_w: f32) -> (word_w, code_w, modes_w: f32, said: Mln_Modes) {
	if level_w > 0 && mln_word_fits(c, room, level_w) do word_w = level_w
	if word_w == 0 && level_w > 0 do return
	for try in ([3]Mln_Modes{c.modes, c.modes & {.Ultracode}, c.modes & {.Persistent}}) do if mw := mln_modes_said_w(c.spec, try); mw > 0 && mln_word_fits(c, room, word_w + mw) {
		modes_w, said = mw, try
		break
	}
	if cw := mln_code_w(); c.code && mln_word_fits(c, room - cw, word_w + modes_w) do code_w = cw
	return
}

MODEL_CHIP_OUT :: f32(4) // how far a skin's button stands out of its rect, left and right

draw_model_chip :: proc(dl: ^Draw_List, r: Rect, c: Model_Chip, hot: bool, th: ^Theme) {
	opts, n, k := mln_chip_level(c)
	cy := r.y + r.h * 0.5
	pop := c.live && !c.side && c.badge.on ? acct_shown(r, c.badge) : 1
	if c.live && c.side == g_mln.side && g_mln.fly.on do return // on its way (model_line_draw)
	if skin_draw_button(dl, Rect{r.x - MODEL_CHIP_OUT, r.y + 1, r.w + MODEL_CHIP_OUT * 2, r.h - 2}, (r.h - 2) * 0.5, th, .Secondary, hot, false, -1.0) {
		// Clear White Aqua Gel pill behind model switcher!
	}
	mln_draw_mark(dl, r.x + COMPOSER_CHIP_LOGO_X, cy, c.spec.logo_id, true, th, c.badge, pop, skin_button_ground(th, r, acct_ground(th)))
	x := r.x + chip_label_x(c)
	right := r.x + r.w - COMPOSER_CHIP_CHEV_W
	if c.need != .None {
		// What to do, in the words' own colour: it is the next step, not a detail. While the chip widens
		// to it the words are uncovered rather than cut.
		text, _ := chip_need_fit(c.spec.provider, c.need, max(0, right - x))
		if c.live && chip_settling() {
			old := clip_push(dl, Rect{x, r.y, max(0, right - x), r.h})
			draw_text_centered_y(dl, text, x, r, MLN_PT, th.text, .Regular)
			dl.clip = old
		} else do draw_text_ellipsized(dl, text, x, r, max(0, right - x), MLN_PT, th.text, .Regular)
		return
	}
	word := n > 0 ? effort_label(opts[k]) : ""
	word_w := n > 0 ? measure_text(word, MLN_PT, .Regular) + 9 : 0
	code_w, modes_w: f32
	said: Mln_Modes
	word_w, code_w, modes_w, said = mln_chip_parts(c, right - x, word_w)
	name_w := right - x - word_w - code_w - modes_w
	x += mln_draw_name(dl, mln_name(c.spec), x, r, name_w, hot ? th.text : th.text_secondary, hot ? th.text_secondary : th.text_muted, th)
	if code_w > 0 do mln_draw_code(dl, x, r, true, hot ? th.text_secondary : th.text_muted)
	x += code_w
	if word_w > 0 do draw_text_ellipsized(dl, word, x + 9, r, word_w, MLN_PT, hot ? th.text_secondary : th.text_muted, .Regular)
	if modes_w > 0 do mln_draw_modes_said(dl, c.spec, x + word_w, r, said, hot ? th.text_secondary : th.text_muted)
}

// ── Providers and their names ───────────────────────────────────────────────

mln_tab_of :: proc(cat: []Model_Spec, id: string) -> string {
	base, _ := acp_model_split(id)
	for m in cat do if m.id == base do return m.provider == .Acp ? m.id : provider_name(m.provider)
	if prov, ok := model_cli_default_provider(id); ok do return provider_name(prov)
	prov := model_infer_provider(id)
	return prov == .Acp && len(cat) > 0 ? mln_tab_of(cat, cat[0].id) : provider_name(prov)
}

// The chosen model's provider first: its logo is the one in the composer.
mln_tabs :: proc(cat: []Model_Spec) -> []Mln_Tab {
	out := make([dynamic]Mln_Tab, 0, MLN_TABS, context.temp_allocator)
	own := mln_tab_of(cat, mln_selected_id())
	for pass in 0 ..< 2 {
		for prov in Agent_Provider {
			key := provider_name(prov)
			if prov == .Acp || (key == own) != (pass == 0) || (pass == 1 && !agent_defaults_enabled(prov)) do continue
			has := false
			for m in cat do if m.provider == prov {has = true; break}
			st := model_provider_status(prov)
			if !has && pass == 1 {
				// Grok installed but not signed in can still be picked; not installed, it isn't offered.
				if prov == .Grok ? st != .Empty : len(model_provider_note(prov, st)) == 0 do continue
			}
			append(&out, Mln_Tab{key, agent_provider_label(prov), model_logo_for_provider(prov)})
		}
		if !g_mln.side || g_mln.note do for m in cat do if m.provider == .Acp && (m.id == own) == (pass == 0) && (pass == 0 || agent_defaults_acp_enabled(m.id)) && len(out) < MLN_TABS do append(&out, Mln_Tab{m.id, m.label, m.logo_id})
	}
	return out[:]
}

// The model of `tab` that ran last: the chosen one, else the newest chat's.
@(private = "file")
mln_last :: proc(cat: []Model_Spec, tab: string) -> string {
	sel := mln_selected_id()
	if mln_tab_of(cat, sel) == tab do return sel
	best := ""
	at: i64
	if g_app.client.has_state do for &th in g_app.client.state.threads {
		if len(th.model_id) > 0 && i64(th.updated_at) > at && mln_tab_of(cat, th.model_id) == tab do best, at = th.model_id, i64(th.updated_at)
	}
	return best
}

// Nearest the composer first: the model that ran last, then the newest of each in its maker's order,
// then the versions those replaced. The ones the CLI keeps apart are behind "More models", at the far
// end so opening it moves nothing; one of them in use stands with the others.
mln_rows_for :: proc(cat: []Model_Spec, tab: string) -> []Picker_Row {
	out := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
	last := mln_last(cat, tab)
	for m, i in cat do if m.provider == .Acp && m.id == tab {
		append(&out, Picker_Row{kind = .Model, mi = i})
		for s in acp_models_for(m.id) do append(&out, Picker_Row{kind = .Sub, mi = i, sub = s})
	}
	for prov in Agent_Provider {
		if prov == .Acp || provider_name(prov) != tab do continue
		names := make([dynamic]Model_Name, 0, 16, context.temp_allocator)
		more := make([dynamic]Picker_Row, 0, 8, context.temp_allocator)
		for m, i in cat do if m.provider == prov {
			if m.more && m.id != last {
				append(&more, Picker_Row{kind = .Model, mi = i})
				continue
			}
			append(&out, Picker_Row{kind = .Model, mi = i})
			append(&names, mln_name(m))
		}
		older := make([dynamic]Picker_Row, 0, 16, context.temp_allocator)
		#reverse for n, k in names {
			for o in names do if strings.equal_fold(o.name, n.name) && len(n.ver) > 0 && mln_newer(o.ver, n.ver) {
				r := out[k]
				r.old = true
				append(&older, r)
				ordered_remove(&out, k)
				break
			}
		}
		#reverse for r in older do append(&out, r)
		has := len(out) > 0 || len(more) > 0
		if !has && prov != .Grok do append(&out, Picker_Row{kind = .Note, prov = prov})
		// A newer Codex is out: its models may be missing until it's updated.
		if prov == .Codex && codex_update_row_shown() do append(&out, Picker_Row{kind = .Update, prov = prov})
		if has || prov == .Grok do append(&out, Picker_Row{kind = .Cli_Default, prov = prov})
		if len(more) > 0 {
			append(&out, Picker_Row{kind = .More, prov = prov})
			if g_mln.more do append(&out, ..more[:])
		}
	}
	// A chat can run on a model the list no longer has (an older one, a dated ID): it is still the one
	// in use. A listed model of the same name is the same model.
	if sel := mln_selected_id(); mln_tab_of(cat, sel) == tab {
		listed := false
		for r in out do if picker_pick(cat, r) == sel {listed = true; break}
		if !listed {
			spec := model_spec_by_id(sel)
			#reverse for r, k in out do if r.kind == .Model && cat[r.mi].provider != .Acp && cat[r.mi].label == spec.label do ordered_remove(&out, k)
			inject_at(&out, 0, Picker_Row{kind = .Chosen, prov = spec.provider})
		}
	}
	if len(last) > 0 {
		for r, k in out do if picker_pick(cat, r) == last {
			copy(out[1:k + 1], out[:k])
			out[0] = r
			break
		}
	}
	return out[:]
}

mln_rows :: proc(cat: []Model_Spec) -> []Picker_Row {
	p := &g_mln
	if q := mln_query(); len(q) > 0 do return picker_rows_for(cat, q, "", acp = !p.side || p.note)
	return mln_rows_for(cat, p.tab)
}

mln_spec :: proc(cat: []Model_Spec, r: Picker_Row) -> Model_Spec {
	switch r.kind {
	case .Model:
		m := cat[r.mi]
		if m.provider == .Acp do m.efforts = acp_model_efforts(m.id)
		return m
	case .Cli_Default:
		return model_cli_default_spec(r.prov)
	case .Chosen:
		return model_spec_by_id(mln_selected_id())
	case .Sub:
		return Model_Spec{id = picker_pick(cat, r), provider = .Acp, logo_id = cat[r.mi].logo_id, efforts = r.sub.efforts}
	case .Note, .Back, .Update, .More:
	}
	return {}
}

// The level row `k` runs at when it is picked now.
@(private = "file")
mln_row_level :: proc(spec: Model_Spec, hot: bool) -> Effort_Level {
	p := &g_mln
	if hot && p.look >= 0 {
		opts, n := mln_steps(spec)
		if p.look < n do return opts[p.look]
	}
	if hot && p.has_pend do return p.pend
	if _, lv, typed := picker_parse_query(mln_query()); typed && spec.efforts != {} && (lv == .Default || lv in spec.efforts) do return lv == .Default ? spec.default_effort : lv
	return mln_saved(spec)
}

@(private = "file")
mln_take :: proc(cat: []Model_Spec, r: Picker_Row, hot: bool) -> string {
	pick := picker_pick(cat, r)
	if len(pick) == 0 do return ""
	mln_fly_from(cat, pick)
	spec := mln_spec(cat, r)
	if _, n := mln_steps(spec); n > 0 {
		if lv := mln_row_level(spec, hot); lv != mln_saved(spec) do mln_level_pick(spec, lv)
	}
	return pick
}

@(private = "file")
mln_fly_from :: proc(cat: []Model_Spec, pick: string) {
	p := &g_mln
	p.fly = {}
	rows := mln_rows(cat)
	l := mln_layout(cat, rows)
	f := &p.fly
	for r, k in rows do if picker_pick(cat, r) == pick {
		if (l.own && k == 0) || (p.qn == 0 && pick == mln_selected_id()) do return // there already
		f.on, f.k, f.go = true, k, {value = 1}
		if g := mln_row_geo(&l, cat, r, k); g.word > 0 do f.word = g.word - g.beside
		break
	}
	if !f.on do return
	f.over = abs(l.x - p.trigger.x - mln_label_x()) < 1
	f.l = {l.x, l.y0, p.scroll, l.vp, l.own}
	for tab, i in l.tabs do f.keys[i], f.xs[i] = tab.key, l.tab_x[i]
	f.n = len(l.tabs)
	if !l.own && p.qn == 0 do f.was_n = copy(f.was[:], mln_name_text(mln_name(mln_current())))
}

// How lit row k is with the highlight at `at`.
mln_lit :: proc(at: f32, k: int) -> f32 {return clamp(1 - abs(at - f32(k)), 0, 1)}

mln_mix :: proc(a, b: Color, t: f32) -> Color {return mix_rgb(a, b, t, a[3] + (b[3] - a[3]) * t)}

// ── Layout ──────────────────────────────────────────────────────────────────

Mln_Layout :: struct {
	own:      bool, // the list starts with the chosen model, on the composer's own row
	foot_end: f32,  // where the composer's own row ends, at the logos
	name_w:   f32,  // the chosen name's room on that row
	word:     bool, // and whether its level fits
	foot:   f32, // centre of the composer's model row
	x:      f32, // the list's names
	y0:     f32, // centre of row 0, unscrolled
	vp:     Rect,
	right:  f32,
	band:   f32, // a row is the pointer's all the way to here, where the longest one ends with its levels
	cell:   f32, // one level on a line; 0 = no room for lines
	tabs:   []Mln_Tab,
	tab_x:  [MLN_TABS]f32, // logos' centres
	step:   f32, // between them
	code_w: f32, // what Code Mode takes on the composer's own row
	bounds: Rect,
}

mln_layout :: proc(cat: []Model_Spec, rows: []Picker_Row) -> (l: Mln_Layout) {
	p := &g_mln
	t := p.trigger
	l.foot = t.y + t.h * 0.5
	l.right = p.sheet.x + p.sheet.w - 16
	l.tabs = mln_tabs(cat)
	name_x := t.x + mln_label_x()

	// The logos start past everything the composer's own row can show, so nothing moves under the
	// pointer. Short of room, in turn: the logos stand closer, the line's
	// steps close up, then the line, Code Mode, the level and the end of the name give way, and last the
	// logos that still don't fit (Tab and typing reach those).
	spec := mln_current()
	opts, n := mln_steps(spec)
	name_w := min(MLN_NAME_MAX, mln_text_w(mln_name(spec)))
	code_w: f32 = 0
	if shown, _, _ := mln_code_for(spec); shown do code_w = mln_code_w()
	offered, _, _ := mln_modes_for(spec)
	modes_w := mln_modes_w(spec, offered)
	if modes_w > 0 do modes_w += 14 // apart from the logos, so the last word doesn't read as one of them
	avail := l.right - name_x
	gaps := f32(max(0, len(l.tabs) - 2))
	logos: f32 = len(l.tabs) > 1 ? 16 + MLN_MARK_R * 2 : 0
	word: f32 = n > 0 ? 12 + MLN_WORD_W : 0
	least := word + code_w + modes_w + f32(n) * MLN_CELL_MIN
	step := MLN_STEP
	fit :: proc(avail, used, gaps: f32) -> f32 {return gaps > 0 ? clamp((avail - used) / gaps, MLN_STEP_MIN, MLN_STEP) : MLN_STEP}
	step = fit(avail, name_w + least + logos, gaps)
	left := avail - name_w - logos - code_w - modes_w - gaps * step
	l.cell = n > 0 ? min(MLN_CELL, (left - word) / f32(n)) : 0
	if l.cell < MLN_CELL_MIN {
		l.cell = 0
		left, modes_w = left + modes_w, 0 // they come with the line, on the row above
		if left < word do word = 0
		if left < 0 do left, code_w = left + code_w, 0
		if left < 0 do name_w = max(MLN_NAME_MIN, name_w + left)
	}
	l.name_w, l.word, l.code_w = name_w, word > 0, code_w
	base := name_x + name_w + code_w + word + modes_w + (l.cell > 0 ? mln_line_w(n, l.cell) : 0) + 16 + MLN_MARK_R
	if len(l.tabs) > 1 {
		if most := 2 + int(max(0, l.right - MLN_MARK_R - base) / step); most < len(l.tabs) {
			for tab, i in l.tabs do if i >= most && tab.key == p.tab do l.tabs[most - 1] = tab // the one in use stays
			l.tabs = l.tabs[:most]
		}
	}
	l.step = step
	l.tab_x[0] = t.x + COMPOSER_CHIP_LOGO_X
	for i in 1 ..< len(l.tabs) do l.tab_x[i] = base + f32(i - 1) * step
	l.foot_end = len(l.tabs) > 1 ? base - MLN_MARK_R - 8 : l.right

	// The chosen model's provider: its names rise out of the composer's. Where the logos leave no room
	// for its levels, the chosen one is listed right above instead, with the whole width for them.
	home := p.qn == 0 && len(l.tabs) > 0 && p.tab == l.tabs[0].key
	own := home && (n == 0 || l.cell > 0)
	l.own = own
	l.x = name_x
	l.y0 = own ? l.foot : l.foot - MLN_ROW
	wide: f32 = 0
	most := 0
	for r, k in rows {
		if k < 40 do wide = max(wide, mln_name_w(cat, r))
		_, rn := mln_steps(mln_spec(cat, r))
		most = max(most, rn)
	}
	if len(rows) > 40 do wide = MLN_NAME_MAX
	need := wide + (most > 0 ? 12 + MLN_WORD_W + f32(most) * MLN_CELL : 0)
	if shown, _, _ := mln_code_for(Model_Spec{provider = .Claude}); shown && p.qn == 0 && p.tab == provider_name(.Claude) do need += mln_code_w()
	if p.qn == 0 {
		most_w: f32
		for r in rows {
			rs := mln_spec(cat, r)
			offered, _, _ := mln_modes_for(rs)
			most_w = max(most_w, mln_modes_w(rs, offered))
		}
		need += most_w
	}
	if p.qn == 0 && !home {
		// Over its logo, as far as the widest name and its levels fit.
		for tab, i in l.tabs do if tab.key == p.tab do l.x = l.tab_x[i] - 7
		l.x = max(name_x, min(l.x, l.right - need))
	}
	l.band = min(l.right, l.x + need + 10)
	room := l.y0 + MLN_ROW * 0.5 - (p.sheet.y + 12)
	h := f32(clamp(min(len(rows), MLN_ROWS_MAX), 1, max(1, int(room / MLN_ROW)))) * MLN_ROW
	l.vp = Rect{l.x - 32, l.y0 + MLN_ROW * 0.5 - h, l.right - l.x + 32, h}
	l.bounds = Rect{t.x, l.vp.y, l.right - t.x, max(t.y + t.h, l.y0 + MLN_ROW * 0.5) - l.vp.y}
	return
}

Mln_Row_Geo :: struct {
	hit:  Rect,
	cy:   f32,
	name: f32,  // the most its name may take
	line: Rect, // {} = none
	word: f32,  // past the line; 0 = none
	code: Rect, // Code Mode; {} = none
	code_short: bool, // only its braces: a narrow window
	beside: f32, // where the composer has it, right after the name
	modes: [Mln_Mode]Rect, // {} = not on this row
	no_word: bool, // a mode that is on took the level's word's room (a narrow window)
	opts: [16]Effort_Level,
	n:    int,
	spec: Model_Spec,
}

mln_row_name :: proc(cat: []Model_Spec, r: Picker_Row) -> (name: Model_Name, from: string) {
	switch r.kind {
	case .Model:
		name = mln_name(cat[r.mi])
		if cat[r.mi].provider == .Acp && g_mln.qn == 0 && len(acp_models_for(cat[r.mi].id)) > 0 do name.ver = "default" // the agent's own choice
	case .Sub:
		name.name, from = acp_model_name(r.sub)
		if g_mln.qn > 0 do from = cat[r.mi].label // whose model it is
		else if strings.equal_fold(from, cat[r.mi].label) do from = ""
	case .Cli_Default:
		name = mln_name(model_cli_default_spec(r.prov))
	case .Chosen:
		name = mln_name(model_spec_by_id(mln_selected_id()))
	case .Note:
		name.name = model_row_note(r.prov)
	case .Update:
		name.name, from = codex_update_row_text(g_app.locale)
	case .More:
		name.name = tr(g_app.locale, g_mln.more ? .Fewer_Models : .More_Models)
	case .Back:
	}
	return
}

@(private = "file")
mln_name_w :: proc(cat: []Model_Spec, r: Picker_Row) -> f32 {
	name, from := mln_row_name(cat, r)
	w := min(MLN_NAME_MAX, mln_text_w(name))
	if len(from) > 0 do w += 8 + min(140, measure_text(from, MLN_PT - 1, .Regular))
	return w
}

mln_row_geo :: proc(l: ^Mln_Layout, cat: []Model_Spec, r: Picker_Row, k: int) -> (g: Mln_Row_Geo) {
	g.spec = mln_spec(cat, r)
	g.opts, g.n = mln_steps(g.spec)
	g.cy = l.y0 - f32(k) * MLN_ROW + g_mln.scroll
	// Beside the logos a row ends where they begin; the rows above have the whole width.
	end := l.own && abs(g.cy - l.foot) < MLN_ROW * 0.9 ? l.foot_end : l.right
	lined := k == g_mln.at || (l.own && k == 0) // the composer's own always has it, dimmed
	shown, on, _ := mln_code_for(g.spec)
	code_w: f32 = shown && lined && g_mln.qn == 0 && r.kind != .More && picker_selectable(r) ? mln_code_w() : 0
	least: f32 = g.n > 0 ? 12 + MLN_WORD_W + f32(g.n) * MLN_CELL_MIN : 0
	offered: Mln_Modes
	if lined && g_mln.qn == 0 && picker_selectable(r) do offered, _, _ = mln_modes_for(g.spec)
	room := end - l.x - least - min(mln_name_w(cat, r), MLN_NAME_ROW)
	if offered != {} {
		// Against the line at its shortest and this model's own longest level, not any model's. Without
		// room for both, the ones that are on stay, so what is on can always be turned off here.
		_, on, _ := mln_modes_for(g.spec)
		fit := room + (12 + MLN_WORD_W) - (7 + mln_word_most(g.opts, g.n)) - (code_w > 0 ? mln_code_w(short = true) : 0)
		if g.n == 0 do fit = end - l.x - min(mln_name_w(cat, r), MLN_NAME_ROW) - code_w
		pick :: proc(spec: Model_Spec, offered, on: Mln_Modes, fit: f32) -> Mln_Modes {
			tries := [8]Mln_Modes{offered, on, on & {.Ultracode}, on & {.Fast}, offered & {.Ultracode}, on & {.Persistent}, on & {.Speed}, offered & {.Persistent}}
			for try in tries do if try != {} && mln_modes_w(spec, try) <= fit do return try
			return {}
		}
		kept := pick(g.spec, offered, on, fit)
		// Still without room for one that is on: the level's word goes before it does. The line still
		// shows the level, and the composer says it.
		// Once it has, it stays so until the names close, so turning one off doesn't take both away
		// from under the pointer.
		if g.n > 0 && (on - kept != {} || g_mln.wordless) {
			if more := pick(g.spec, offered, on, fit + mln_word_most(g.opts, g.n) + 3); g_mln.wordless ? card(more) > card(kept) : card(more & on) > card(kept & on) {
				kept, g.no_word = more, true
				g_mln.wordless = true
			}
		}
		offered = kept
		if offered != {} && g.n > 0 do room += (12 + MLN_WORD_W) - (7 + (g.no_word ? -3 : mln_word_most(g.opts, g.n)))
	}
	modes_w := mln_modes_w(g.spec, offered)
	if code_w > room - modes_w {
		g.code_short = true
		code_w = mln_code_w(short = true)
		if code_w > room - modes_w do code_w = 0
	}
	least += code_w + modes_w
	full := mln_name_w(cat, r)
	g.name = max(end - l.x - least, min(full, end - l.x, MLN_NAME_ROW))
	w := min(full, g.name)
	g.hit = Rect{l.x - 10, g.cy - MLN_ROW * 0.5, min(max(w + 20, l.band - l.x + 10), end - l.x + 10), MLN_ROW}
	if !lined do return
	if code_w > 0 {
		g.code = Rect{l.x + w + 3, g.hit.y, code_w, MLN_ROW}
		g.hit.w = max(g.hit.w, g.code.x + g.code.w - g.hit.x)
	}
	place :: proc(g: ^Mln_Row_Geo, offered: Mln_Modes, from: f32) {
		x := from
		for m in Mln_Mode do if m in offered {
			mw := mln_mode_room(g.spec, m)
			g.modes[m] = Rect{x + MLN_MODE_GAP * 0.5, g.hit.y, mw, MLN_ROW}
			x += mw
		}
		if offered != {} do g.hit.w = max(g.hit.w, x + 10 - g.hit.x)
	}
	if g.n == 0 {
		place(&g, offered, l.x + w + code_w)
		return
	}
	most := g.no_word ? 0 : mln_word_most(g.opts, g.n)
	g.beside = l.x + w + (on && code_w > 0 ? code_w : 0) + 9
	at := l.x + w + code_w + 9
	if at + most > end + 1 do return
	g.word = at
	x := l.x + w + code_w + 3
	if cell := min(MLN_CELL, (end - x - 4 - most - modes_w) / f32(g.n)); cell >= MLN_CELL_MIN {
		g.line = Rect{x, g.hit.y, mln_line_w(g.n, cell), MLN_ROW}
		g.word = x + g.line.w + 4
	}
	g.hit.w = max(g.hit.w, g.word + most + 10 - g.hit.x)
	place(&g, offered, g.word + most)
	return
}

// The composer's own model while another provider's names are up. {} = its line doesn't fit there.
mln_foot_geo :: proc(l: ^Mln_Layout, cat: []Model_Spec) -> (g: Mln_Row_Geo) {
	p := &g_mln
	if p.qn > 0 || l.cell <= 0 || len(l.tabs) == 0 || p.tab == l.tabs[0].key do return
	f := l^
	f.own, f.x, f.y0, f.band = true, p.trigger.x + mln_label_x(), l.foot - p.scroll, 0
	return mln_row_geo(&f, cat, Picker_Row{kind = .Chosen}, 0)
}

model_line_bounds :: proc(trigger, sheet: Rect) -> Rect {
	g_mln.trigger, g_mln.sheet = trigger, sheet
	cat := model_catalog_slice()
	l := mln_layout(cat, mln_rows(cat))
	return l.bounds
}

// Where it stands: under the composer's box, or under the side chat's, with that pane as its room.
// `drawn` and `veil` are what model_line_draw blurs.
model_line_place :: proc(composer, sheet: Rect, width, height: f32) -> (trigger, room, drawn, veil: Rect) {
	if g_mln.note {
		trigger, room, drawn = note_pick_place(&g_app, width, height)
		return
	}
	if !g_mln.side do return composer, sheet, sheet_drawn_rect(sheet, width, height), {}
	pane := g_side.pane_r
	if !g_side.docked do return g_side.model_r, pane, pane, {}
	return g_side.model_r, pane, sheet_drawn_rect(sheet, width, height), Rect{pane.x + 1, pane.y, pane.w - 1, pane.h}
}

model_line_showing :: proc() -> bool {return g_mln.shown}

// For tests: where things are, in this frame's layout.
model_line_tab_rect :: proc(key: string) -> Rect {
	cat := model_catalog_slice()
	l := mln_layout(cat, mln_rows(cat))
	for tab, i in l.tabs do if tab.key == key do return Rect{l.tab_x[i] - MLN_MARK_R, l.foot - MLN_MARK_R, MLN_MARK_R * 2, MLN_MARK_R * 2}
	return {}
}
model_line_row :: proc(id: string) -> (g: Mln_Row_Geo, ok: bool) {
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	l := mln_layout(cat, rows)
	for r, k in rows do if picker_pick(cat, r) == id do return mln_row_geo(&l, cat, r, k), true
	return
}
model_line_code_rect :: proc() -> Rect {
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	if g_mln.at < 0 || g_mln.at >= len(rows) do return {}
	l := mln_layout(cat, rows)
	return mln_row_geo(&l, cat, rows[g_mln.at], g_mln.at).code
}
model_line_mode_rect :: proc(m: Mln_Mode) -> Rect {
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	if g_mln.at < 0 || g_mln.at >= len(rows) do return {}
	l := mln_layout(cat, rows)
	return mln_row_geo(&l, cat, rows[g_mln.at], g_mln.at).modes[m]
}
model_line_highlighted :: proc() -> string {
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	return g_mln.at >= 0 && g_mln.at < len(rows) ? picker_pick(cat, rows[g_mln.at]) : ""
}

// ── Input ───────────────────────────────────────────────────────────────────

model_line_open :: proc(x, y: f32, pressed := false, side := false, note := false) {
	models_check_acp()     // off the main thread: the names show at once, a new agent joins them
	models_refresh_maybe() // retries missing CLIs on background thread (rate-limited by MODEL_RETRY_SECS)
	if !side do acct_shut() // account_badge.odin
	p := &g_mln
	was, trigger, sheet, serial := p.open, p.trigger, p.sheet, p.serial + 1
	p^ = {side = side, note = note, at = 0, look = -1, serial = serial, open = was, trigger = trigger, sheet = sheet, swap = spring_init(1)}
	p.field.ext = p.query[:]
	p.open.target = 1
	p.tab = mln_tab_of(model_catalog_slice(), mln_selected_id())
	p.glow = {}
	p.seed, p.seeded, p.carry = {x, y}, pressed, pressed
}

// The provider whose names show (a logo, Tab, tests).
model_line_go :: proc(key: string) {
	p := &g_mln
	if p.qn == 0 && p.tab == key do return
	field_clear(mln_field())
	p.tab, p.qn, p.scroll, p.at, p.more = key, 0, 0, 0, false
	p.look, p.has_pend, p.held = -1, false, .None
	p.swap = {value = 0, target = 1}
	p.glow = {}
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	if len(rows) > 0 && !picker_selectable(rows[0]) do p.at = mln_next(rows, 0, 1)
}

@(private = "file")
mln_next :: proc(rows: []Picker_Row, from, dir: int) -> int {
	for k := from + dir; k >= 0 && k < len(rows); k += dir do if picker_selectable(rows[k]) do return k
	return from
}

// The row stays where it is; its models come and go past it.
@(private = "file")
mln_toggle_more :: proc() {
	g_mln.more = !g_mln.more
	g_mln.reveal = true
}

@(private = "file")
mln_set_at :: proc(k: int) {
	p := &g_mln
	if p.at == k do return
	p.at, p.look, p.has_pend = k, -1, false
}

// How the pointer has moved over the last moment.
@(private = "file")
mln_heading :: proc(pt: [2]f32) -> (d: [2]f32, ok: bool) {
	p := &g_mln
	if p.trail_n == 0 do return
	a := p.trail[p.trail_n - 1]
	for q in p.trail[:p.trail_n] do if g_app.elapsed_sec - q.t < MLN_AIM_S {a = q; break}
	d = pt - {a.x, a.y}
	return d, math.hypot(d.x, d.y) >= 3
}

// On its way up to the names between x0 and x1, whose lowest is at `y`: carried on as it is going, a
// little steeper at most, it gets there.
@(private = "file")
mln_aiming :: proc(pt: [2]f32, x0, x1, y: f32) -> bool {
	d, ok := mln_heading(pt)
	up := -d.y + abs(d.x) * 0.04
	if !ok || -d.y < abs(d.x) * 0.08 do return false // straight across, as near as a hand goes
	x := pt.x + d.x * max(0, pt.y - y) / up
	return x > x0 && x < x1
}

// Going right along a row, give or take the arc a hand makes.
@(private = "file")
mln_along :: proc(pt: [2]f32) -> bool {
	d, ok := mln_heading(pt)
	return ok && d.x > 0 && abs(d.y) < d.x * 0.75
}

@(private = "file")
mln_track :: proc(x, y: f32) {
	p := &g_mln
	if p.trail_n == len(p.trail) {
		copy(p.trail[:], p.trail[1:])
		p.trail_n -= 1
	}
	p.trail[p.trail_n] = {x, y, g_app.elapsed_sec}
	p.trail_n += 1
}

model_line_hover :: proc(x, y: f32) {
	p := &g_mln
	if p.query_drag {
		f := mln_field()
		anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
		pointer_select(f, anchor, ff_text_index(field_str(f), x - p.query_text_x, MLN_PT + 1))
		return
	}
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	l := mln_layout(cat, rows)
	if p.drag {
		if p.at < 0 || p.at >= len(rows) do return
		g := mln_row_geo(&l, cat, rows[p.at], p.at)
		if g.line.w <= 0 do return
		if k := mln_level_at(g.line, g.n, x); k != p.look {
			p.look = k
			haptic(.Alignment)
		}
		return
	}
	if p.seeded {
		if math.hypot(x - p.seed.x, y - p.seed.y) < MLN_SEED do return
		p.seeded = false
	}
	defer mln_track(x, y)
	pt := [2]f32{x, y}
	p.held = .None // set again below while the pointer is still on something it is only crossing

	// The highlighted name first: its line reaches over the rows' ends.
	k := -1
	if rect_contains(l.vp, x, y) do for r, i in rows {
		cy := l.y0 - f32(i) * MLN_ROW + p.scroll
		if abs(y - cy) > MLN_ROW * 0.5 || !picker_selectable(r) do continue
		if rect_contains(mln_row_geo(&l, cat, r, i).hit, x, y) do k = i
	}
	if k >= 0 {
		g := mln_row_geo(&l, cat, rows[k], k)
		if k == p.at {
			p.look = g.line.w > 0 && rect_contains(g.line, x, y) ? mln_level_at(g.line, g.n, x) : -1
			return
		}
		if p.at >= 0 && p.at < len(rows) {
			h := mln_row_geo(&l, cat, rows[p.at], p.at)
			if e := h.line.x + h.line.w; h.line.w > 0 && x < e && mln_along(pt) {
				p.held, p.held_row, p.held_at = .Row, k, g_app.elapsed_sec + MLN_HOLD_S
				return
			}
		}
		mln_set_at(k)
		return
	}
	p.look = -1
	if p.qn > 0 || abs(y - l.foot) > p.trigger.h * 0.5 + 2 do return
	to := ""
	foot := mln_foot_geo(&l, cat)
	own_end := max(p.trigger.x + p.trigger.w, foot.hit.x + foot.hit.w)
	for tab, i in l.tabs {
		if i == 0 ? x >= p.trigger.x && x < own_end : abs(x - l.tab_x[i]) < min(MLN_MARK_R + 4, l.step * 0.5) do to = tab.key
	}
	if len(to) == 0 || to == p.tab do return
	wide: f32 = 0
	for r, i in rows do if i < MLN_ROWS_MAX do wide = max(wide, mln_name_w(cat, r))
	x1 := l.x + wide + 26
	if p.at >= 0 && p.at < len(rows) {
		g := mln_row_geo(&l, cat, rows[p.at], p.at) // its line reaches further
		x1 = max(x1, g.hit.x + g.hit.w)
	}
	if mln_aiming(pt, l.x - 14, x1, l.y0) {
		p.held, p.held_tab, p.held_at = .Tab, to, g_app.elapsed_sec + MLN_HOLD_S
		return
	}
	model_line_go(to)
}

// The pointer stopped on what it was only crossing: it meant it.
@(private = "file")
mln_settle_held :: proc() -> (waiting: bool) {
	p := &g_mln
	if p.held == .None do return false
	if g_app.elapsed_sec < p.held_at do return true
	held := p.held
	p.held = .None
	if held == .Tab do model_line_go(p.held_tab)
	else do mln_set_at(p.held_row)
	return false
}

// A press. `pick` is a model to run with; close: there was nothing there.
model_line_click :: proc(x, y: f32, clicks := 1, mods: u32 = 0) -> (pick: string, close: bool) {
	p := &g_mln
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	l := mln_layout(cat, rows)
	p.held = .None
	if p.qn > 0 {
		qx := p.trigger.x + mln_label_x()
		qr := Rect{qx, p.trigger.y, max(10, l.right - qx), p.trigger.h}
		if rect_contains(qr, x, y) {
			f := mln_field()
			if f.marked_len == 0 {
				tx := p.query_text_x > 0 ? p.query_text_x : qx
				at := ff_text_index(field_str(f), x - tx, MLN_PT + 1)
				if clicks >= 2 {
					lo, hi := text_unit_range(field_str(f), at, clicks)
					pointer_select(f, lo, hi)
					p.query_drag = false
				} else {
					anchor := at
					if (mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
					pointer_select(f, anchor, at)
					if anchor == at do f.sel_anchor = at
					p.query_drag = true
				}
			}
			return "", false
		}
	}
	if rect_contains(l.vp, x, y) do for r, k in rows {
		g := mln_row_geo(&l, cat, r, k)
		if !picker_selectable(r) || !rect_contains(g.hit, x, y) do continue
		if r.kind == .Update {
			codex_update_start() // stays open to show it
			return
		}
		if r.kind == .Note {
			model_sign_in(&g_app, r.prov)
			return
		}
		if r.kind == .More {
			mln_set_at(k)
			mln_toggle_more()
			return
		}
		if k == p.at && g.code.w > 0 && rect_contains(g.code, x, y) && !p.seeded {
			code_mode_toggle(&g_app) // code_mode.odin; the names stay up to show it
			return
		}
		if k == p.at && !p.seeded do for r, m in g.modes do if rect_contains(r, x, y) {
			mln_mode_toggle(g.spec, m) // the names stay up to show it
			return
		}
		if k == p.at && g.line.w > 0 && rect_contains(g.line, x, y) && !p.seeded {
			p.look, p.drag = mln_level_at(g.line, g.n, x), true // taken when it is let go
			return
		}
		mln_set_at(k)
		return mln_take(cat, r, true), false
	}
	if !p.side && acct_press_in_picker(&g_app, p.trigger, x, y) do return // account_badge.odin: the names stay
	if p.qn == 0 && abs(y - l.foot) <= p.trigger.h * 0.5 + 2 {
		for tab, i in l.tabs do if i > 0 && abs(x - l.tab_x[i]) < min(MLN_MARK_R + 4, l.step * 0.5) {
			if tab.key != p.tab {
				model_line_go(tab.key)
				return
			}
			return len(rows) > 0 ? mln_take(cat, rows[0], false) : "", false
		}
	}
	return "", true
}

// The button let go: a drag along a line takes its level, and a press that opened the picker and was
// carried to a name takes the name.
model_line_release :: proc(x, y: f32) -> (pick: string) {
	p := &g_mln
	if p.query_drag {
		f := mln_field()
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
		p.query_drag = false
		return ""
	}
	drag, carry := p.drag, p.carry && !p.seeded
	p.drag, p.carry = false, false
	if !drag && !carry do return ""
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	if p.at < 0 || p.at >= len(rows) do return ""
	if carry {
		l := mln_layout(cat, rows)
		if !rect_contains(mln_row_geo(&l, cat, rows[p.at], p.at).hit, x, y) do return ""
		if rows[p.at].kind == .More {
			mln_toggle_more()
			return ""
		}
	}
	return mln_take(cat, rows[p.at], true)
}

model_line_wheel :: proc(x, y, dy: f32) {
	p := &g_mln
	p.scroll += dy // up brings the names further up down
	cat := model_catalog_slice()
	rows := mln_rows(cat)
	l := mln_layout(cat, rows)
	mln_clamp(&l, len(rows))
	if !p.drag {
		p.trail_n = 0
		p.seeded = false
		model_line_hover(x, y)
	}
}

@(private = "file")
mln_clamp :: proc(l: ^Mln_Layout, n: int) {
	p := &g_mln
	if p.reveal && p.at >= 0 {
		m: f32 = f32(n) * MLN_ROW > l.vp.h ? MLN_ROW : 0
		y := f32(p.at) * MLN_ROW
		p.scroll = clamp(p.scroll, y + MLN_ROW + m - l.vp.h, y - m)
	}
	p.reveal = false
	p.scroll = clamp(p.scroll, 0, max(0, f32(n) * MLN_ROW - l.vp.h))
}

// Keys and text. used = false: not the picker's.
model_line_event :: proc(ev_in: Event) -> (pick: string, used, close: bool) {
	ev := ev_in
	p := &g_mln
	f := mln_field()
	h := field_history_for(f, p.serial)
	cat := model_catalog_slice()
	if ev.kind == .IME_Marked {
		_ = field_handle_event(f, ev)
		p.qn = f.len
		return "", true, false
	}
	if ev.kind == .Text {
		text := string(ev.text[:ev.text_len])
		if f.len == 0 && f.marked_len == 0 && text == " " do return
		field_history_sync(h, g_app.elapsed_sec)
		if field_handle_event(f, ev) do model_line_after_edit(cat)
		return "", true, false
	}
	if ev.kind != .Key_Down do return
	if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Escape) do return "", true, false

	has_cmd := (ev.mods & MOD_CMD) != 0
	has_alt := (ev.mods & MOD_ALT) != 0
	has_ctrl := (ev.mods & MOD_CTRL) != 0
	has_shift := (ev.mods & MOD_SHIFT) != 0

	// ⌘A/⌘C/⌘X/⌘V/⌘Z/⌘⇧Z work even when model_line_event is called directly.
	if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
		field_history_sync(h, g_app.elapsed_sec)
		_, changed := edit_field_apply(f, cmd, false, h, g_app.elapsed_sec)
		if changed {
			field_history_sync(h, g_app.elapsed_sec)
			model_line_after_edit(cat)
		}
		return "", true, false
	}

	// Native macOS Emacs/Cocoa Ctrl bindings (Ctrl+A/E/B/F/W/U/K/D).
	if has_ctrl && !has_cmd && !has_alt {
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		if field_handle_event(f, ev) {
			if field_str(f) != before do model_line_after_edit(cat)
			return "", true, false
		}
		return
	}
	if has_ctrl do return

	rows := mln_rows(cat)
	has := p.at >= 0 && p.at < len(rows)
	used = true
	#partial switch ev.key {
	case .Up:
		if has_cmd || has_alt do return "", false, false
		mln_set_at(mln_next(rows, p.at, 1))
		p.look = -1
	case .Down:
		if has_cmd || has_alt do return "", false, false
		k := mln_next(rows, p.at, -1)
		if k == p.at do return "", true, f.len == 0 // past the name in the composer: back to it
		mln_set_at(k)
	case .Right, .Left:
		if has_cmd && has_alt do return "", false, false
		if f.len > 0 || has_shift || has_cmd || has_alt {
			_ = field_handle_event(f, ev)
			return "", true, false
		}
		if !has do return "", f.len == 0, false
		spec := mln_spec(cat, rows[p.at])
		opts, n := mln_steps(spec)
		if n == 0 do break
		e := opts[clamp(mln_step_of(opts, n, mln_row_level(spec, true)) + (ev.key == .Right ? 1 : -1), 0, n - 1)]
		p.look = -1
		if spec.id == mln_selected_id() && f.len == 0 do mln_level_pick(spec, e)
		else do p.pend, p.has_pend = e, true
	case .Home, .End:
		if f.len > 0 {
			_ = field_handle_event(f, ev)
			return "", true, false
		}
		return "", false, false
	case .Tab:
		if has_cmd || has_alt do return "", false, false
		tabs := mln_tabs(cat)
		at := 0
		for tab, i in tabs do if tab.key == p.tab do at = i
		if len(tabs) > 0 do model_line_go(tabs[(at + (has_shift ? len(tabs) - 1 : 1)) % len(tabs)].key)
	case .Backspace:
		if f.len == 0 do break
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_handle_event(f, ev)
		if field_str(f) != before do model_line_after_edit(cat)
	case .Delete:
		if f.len == 0 do break
		before := strings.clone(field_str(f), context.temp_allocator)
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_handle_event(f, ev)
		if field_str(f) != before do model_line_after_edit(cat)
	case .Escape:
		if has_cmd || has_alt do return "", false, false
		if f.len == 0 && f.marked_len == 0 do return "", true, true
		field_history_sync(h, g_app.elapsed_sec)
		_ = field_delete_range(f, 0, f.len)
		f.marked_len = 0
		model_line_after_edit(cat)
	case .Space:
		if has_cmd || has_alt do return "", false, false
		return "", f.len > 0, false // arrives as text
	case .Enter:
		if has_cmd || has_alt do return "", false, false
		if !has do break
		if rows[p.at].kind == .Update {
			codex_update_start()
			break
		}
		if rows[p.at].kind == .Note {
			model_sign_in(&g_app, rows[p.at].prov)
			return "", true, false
		}
		if rows[p.at].kind == .More {
			mln_toggle_more()
			break
		}
		return mln_take(cat, rows[p.at], true), true, false
	case:
		return "", false, false
	}
	p.reveal = true
	p.seeded = false
	p.glow = spring_init(f32(p.at)) // a key's step is there at once
	return
}

@(private = "file")
mln_query_changed :: proc(cat: []Model_Spec) {
	p := &g_mln
	p.scroll, p.look, p.has_pend, p.held, p.at = 0, -1, false, .None, 0
	if rows := mln_rows(cat); len(rows) == 0 do p.at = -1
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Every frame while open, and with open = false after it closes until it has faded. True: it moves.
// `drawn` is the pane as it is drawn, which off macOS goes past the window's edges: all of it is blurred,
// or `veil` alone.
model_line_draw :: proc(dl: ^Draw_List, trigger, sheet, drawn: Rect, mx, my: f32, th: ^Theme, dt: f32, open: bool, out_ime_rect: ^[4]f32 = nil, veil := Rect{}) -> (anim: bool) {
	p := &g_mln
	p.trigger = trigger
	if !open && !p.shown do return false
	p.sheet = sheet
	p.open.target = open ? 1 : 0
	still: bool
	when !ODIN_TEST do still = diri_os_reduce_motion()
	anim = spring_step(&p.open, dt, open ? MLN_OPEN_S : MLN_CLOSE_S)
	if open || still do p.fly.on = false
	if !open && p.open.value < 0.01 && !p.fly.on {
		p.shown, p.open = false, {}
		return false
	}
	p.shown = true
	f := &p.fly
	if f.on {
		f.on = spring_step(&f.go, dt, MLN_FLY_S, 0, 0.004)
		anim = true
	}
	if open do anim |= mln_settle_held()
	anim |= spring_step(&p.swap, dt, 0.14)
	o := clamp(p.open.value, 0, 1)
	// What the composer's row says goes first: the line and the logos stand on the same spot.
	composer_row_cover(dl, Rect{trigger.x, trigger.y, max(0, sheet.x + sheet.w - 12 - trigger.x), trigger.h}, min(1, o * 4), th)

	cat := model_catalog_slice()
	rows := mln_rows(cat)
	if p.at >= len(rows) do p.at = len(rows) - 1
	l := mln_layout(cat, rows)
	mln_clamp(&l, len(rows))
	if f.k > 0 || f.n > 0 do if !open do l.x, l.y0, p.scroll, l.vp, l.own = f.l.x, f.l.y0, f.l.scroll, f.l.vp, f.l.own
	composer_blur_veil(dl, drawn, o, th, veil)
	p.glow.target = f32(p.at)
	if still do p.glow.value = p.glow.target
	anim |= spring_step(&p.glow, dt, MLN_GLOW_S)
	rise := still || (!open && f.n > 0) ? 0 : 1 - o // after one is taken the others fade where they are
	own := l.own
	foot_th := skin_footer_theme(th, trigger) // skin_blades.odin
	p_th := blades_panel_theme(th)
	th := &p_th // the names stand on the veil, not on a menu

	// The names
	{
		old := clip_push(dl, l.vp)
		defer dl.clip = old
		old_fade := scroll_fade_push(dl, l.vp, f32(len(rows)) * MLN_ROW - l.vp.h - p.scroll, f32(len(rows)) * MLN_ROW)
		defer dl.fade = old_fade
		if len(rows) == 0 do draw_text_centered_y(dl, tr(g_app.locale, .No_Matches), l.x, Rect{l.x, l.y0 - MLN_ROW * 0.5, 300, MLN_ROW}, MLN_PT, th.text_muted, .Regular)
		for r, i in rows {
			k := i
			if !open && f.n > 0 {
				// The one that was taken is the first of the list now; here each is still where it was.
				if p.qn == 0 do k = i == 0 ? f.k : i <= f.k ? i - 1 : i
				if k == f.k && f.over do continue
			}
			g := mln_row_geo(&l, cat, r, k)
			if g.cy < l.vp.y - MLN_ROW || g.cy > l.vp.y + l.vp.h + MLN_ROW do continue
			start := dl.count
			// The name that was pressed neither moves nor fades in; the others rise out of it.
			a, dy := o, f32(0)
			if own && k == 0 do a = open ? 1 : o
			else do dy = rise * 6 + (still ? 0 : (1 - p.swap.value) * 4)
			if !own || k > 0 do a *= clamp(p.swap.value, 0, 1)
			g.cy += dy // before it is drawn: its text is clipped to its own row
			g.line.y += dy
			// The composer's own level is pushed along by the line as it opens, and comes back with it.
			if own && k == 0 && !still && g.line.w > 0 do g.word = g.beside + (g.word - g.beside) * o
			// What Max costs, for as long as it is the level shown; the word under the pointer comes first.
			if k == p.at && o > 0.9 && g.line.w > 0 {
				lv := mln_row_level(g.spec, true)
				if note := effort_usage_note(g.spec, lv); len(note) > 0 {
					cell := g.line.w / f32(g.n)
					tip_hov(true, Rect{mln_stop_x(g.line, mln_step_of(g.opts, g.n, lv), cell) - cell * 0.5, g.line.y, cell, g.line.h}, note, up = true) // up: it stays, and the composer's row is below
				}
			}
			if k == p.at && o > 0.9 do for r, m in g.modes {
				_, _, off := mln_modes_for(g.spec)
				tip(r, mln_mode_tip(g.spec, m, off), key = int(m))
			}
			if k == p.at && o > 0.9 && g.code.w > 0 {
				_, _, locked := mln_code_for(g.spec)
				tip(g.code, locked ? "Set when the chat starts" : g.code_short ? "Code Mode: Claude runs its tools from code, several at a time" : "Claude runs its tools from code, several at a time")
			}
			mln_draw_row(dl, &l, cat, r, k, g, own && k == 0 ? &foot_th : th, p.seeded ? {-1, -1} : {mx, my}, own && k == 0 && !still ? o : 1)
			mln_fade(dl, start, a, 0)
		}
	}

	// The one that was taken, on its way
	if f.on || (!open && f.n > 0) {
		spec := mln_current()
		c := model_chip(spec, true, p.side)
		e := f.go.value
		label := trigger.x + chip_label_x(c)
		x1, y1 := label + (f.over ? (f.l.x - label) * e : 0), trigger.y + (trigger.h - MLN_ROW) * 0.5
		s := dl.count
		y := y1 - 10 * e
		if f.over do y = y1 + (f.l.y0 - f32(f.k) * MLN_ROW + f.l.scroll - MLN_ROW * 0.5 - y1) * e
		opts, n := mln_steps(spec)
		lv := mln_step_of(opts, n, mln_saved(spec))
		word := n > 0 ? effort_label(opts[lv]) : ""
		word_w := n > 0 ? measure_text(word, MLN_PT, .Regular) + 9 : 0
		room := trigger.x + trigger.w - COMPOSER_CHIP_CHEV_W - label // as the composer will have it
		code_w, modes_w: f32
		said: Mln_Modes
		word_w, code_w, modes_w, said = mln_chip_parts(c, room, word_w)
		w := mln_draw_name(dl, mln_name(spec), x1, Rect{x1, y, MLN_NAME_MAX, MLN_ROW}, room - word_w - code_w - modes_w, mln_mix(th.text_secondary, th.text, e), mln_mix(th.text_muted, th.text_secondary, e), th)
		if code_w > 0 do mln_draw_code(dl, x1 + w, Rect{x1, y, MLN_NAME_MAX, MLN_ROW}, true, mln_mix(th.text_muted, th.text_secondary, e))
		w += code_w
		if word_w > 0 do draw_text_centered_y(dl, word, x1 + w + 9 + (f.over ? f.word * e : 0), Rect{x1 + w, y, word_w + f.word, MLN_ROW}, MLN_PT, mln_mix(th.text_muted, th.text_secondary, e), .Regular)
		if modes_w > 0 {
			q := dl.count
			mln_draw_modes_said(dl, spec, x1 + w + word_w, Rect{x1, y, MLN_NAME_MAX, MLN_ROW}, said, th.text_muted)
			if f.over do mln_fade(dl, q, 1 - e, 0) // below, all of it fades
		}
		if !f.over do mln_fade(dl, s, 1 - e, 0)
		s = dl.count
		mln_draw_mark(dl, trigger.x + COMPOSER_CHIP_LOGO_X, l.foot, spec.logo_id, true, th, c.badge)
		if f.keys[0] != mln_tab_of(cat, spec.id) do mln_fade(dl, s, 1 - e, 0)
		if f.was_n > 0 {
			s = dl.count
			draw_text_centered_y(dl, string(f.was[:f.was_n]), x1, trigger, MLN_PT, th.text_muted, .Regular)
			mln_fade(dl, s, o * o, 0)
		}
	}

	// The row in the composer
	start := dl.count
	th = &foot_th
	if p.qn > 0 || mln_field().marked_len > 0 {
		x := trigger.x + mln_label_x()
		qr := Rect{x, trigger.y, max(10, l.right - x), trigger.h}
		p.query_text_x = ff_line_draw(dl, qr, mln_field(), "", true, th, &p.ime, MLN_PT + 1)
		if open && out_ime_rect != nil && p.ime[2] > 0 do out_ime_rect^ = p.ime
	} else {
		if !own && (open || f.n == 0) {
			r := Rect{trigger.x + mln_label_x(), trigger.y, trigger.w, trigger.h}
			spec := mln_current()
			_, code, _ := mln_code_for(spec)
			opts, n := mln_steps(spec)
			foot := mln_foot_geo(&l, cat)
			w := mln_draw_name(dl, mln_name(spec), r.x, r, foot.line.w > 0 ? foot.name : l.name_w, th.text_muted, th.text_muted, th)
			if foot.line.w > 0 {
				if !still do foot.word = foot.beside + (foot.word - foot.beside) * o
				s := dl.count
				mln_draw_level(dl, foot, r, mln_step_of(opts, n, mln_saved(spec)), {-1, -1}, th, still ? 1 : o)
				mln_fade(dl, s, mln_rest(th), 0)
			} else if code && l.code_w > 0 {
				mln_draw_code(dl, r.x + w, r, true, th.text_muted)
				w += l.code_w
			}
			if foot.line.w <= 0 && n > 0 && l.word {
				word := effort_label(opts[mln_step_of(opts, n, mln_saved(spec))])
				draw_text_centered_y(dl, word, r.x + w + 9, Rect{r.x + w, r.y, 120, r.h}, MLN_PT, th.text_muted, .Regular)
				_, modes, _ := mln_modes_for(spec)
				w += 9 + measure_text(word, MLN_PT, .Regular)
				if r.x + w + mln_modes_said_w(spec, modes) <= l.foot_end do mln_draw_modes_said(dl, spec, r.x + w, r, modes, th.text_muted)
			}
		}
		for tab, i in l.tabs {
			on := tab.key == p.tab
			s := dl.count
			x := l.tab_x[i]
			if !open && f.n > 0 {
				if i == 0 && f.keys[0] == tab.key do continue // drawn above
				at := -1
				for q in 0 ..< f.n do if f.keys[q] == tab.key do at = q
				if at < 0 do continue
				x = f.xs[at]
			}
			badge := i == 0 ? mln_badge() : mln_tab_badge(tab.key)
			pop := i == 0 && badge.on ? acct_shown(trigger, badge) : 1
			mln_draw_mark(dl, x, l.foot, tab.logo, on, th, badge, pop)
			if i == 0 && badge.on && open do tip(acct_mark_rect(trigger), acct_tip(g_app.locale, badge), key = 9310)
			if i > 0 {
				mln_fade(dl, s, o, 0)
			}
		}
	}
	if !open do mln_fade(dl, start, o, 0)
	return
}

@(private = "file")
mln_draw_row :: proc(dl: ^Draw_List, l: ^Mln_Layout, cat: []Model_Spec, r: Picker_Row, k: int, g: Mln_Row_Geo, th: ^Theme, pt: [2]f32, o: f32) {
	p := &g_mln
	hot := k == p.at
	box := Rect{l.x, g.cy - MLN_ROW * 0.5, l.right - l.x, MLN_ROW}
	name, from := mln_row_name(cat, r)
	level := mln_row_level(g.spec, hot)
	cur := mln_step_of(g.opts, g.n, level)
	if p.qn > 0 do mln_draw_mark(dl, l.x - mln_label_x() + COMPOSER_CHIP_LOGO_X, g.cy, g.spec.logo_id, hot, th)
	lit := mln_lit(p.glow.value, k)
	// The newest of each stands out; what it replaced, and the CLI's own default, stay back.
	rest := r.old ? th.text_muted : r.kind == .Cli_Default || r.kind == .More ? th.text_secondary : mln_mix(th.text_secondary, th.text, 0.6)
	col := mln_mix(rest, th.text, lit)
	if !picker_selectable(r) do col = th.text_muted
	dim := mln_mix(th.text_muted, th.text_secondary, lit)
	x := l.x
	start := dl.count
	x += mln_draw_name(dl, name, x, box, min(MLN_NAME_MAX, g.name), col, dim, th)
	if p.qn > 0 && r.mask != 0 && mln_text_w(name) <= min(MLN_NAME_MAX, g.name) {
		// The letters the search matched are in the label, which starts with the maker's name.
		label := r.kind == .Model ? cat[r.mi].label : name.name
		if at := strings.index(label, name.name); at >= 0 && at < 64 && r.mask >> uint(at) != 0 {
			dl.count = start
			draw_picker_name(dl, name.name, r.mask >> uint(at), l.x, box, MLN_NAME_MAX, MLN_PT, col, th)
			if len(name.ver) > 0 do draw_text_centered_y(dl, name.ver, l.x + measure_text(name.name, MLN_PT, .Regular) + MLN_VER_GAP, box, MLN_PT, dim, .Regular)
		}
	}
	if len(from) > 0 && l.x + g.name - x > 32 do draw_text_ellipsized(dl, from, x + 8, box, min(140, l.x + g.name - x - 8), MLN_PT - 1, r.kind == .Update && hot ? th.text : th.text_muted, .Regular)
	kept := l.own && k == 0
	if !hot && !kept do return
	start = dl.count
	mln_draw_level(dl, g, box, cur, pt, th, o)
	mln_fade(dl, start, kept ? mln_rest(th) + (1 - mln_rest(th)) * lit : lit, 0) // the line comes in with the highlight
}

// What stands beside a name: Code Mode, the line, the level, then the mode words. `o`: how far it has
// opened from what the composer says; the modes that are on come from there with the level.
@(private = "file")
mln_draw_level :: proc(dl: ^Draw_List, g: Mln_Row_Geo, box: Rect, cur: int, pt: [2]f32, th: ^Theme, o: f32 = 1) {
	code_hot := rect_contains(g.code, pt.x, pt.y)
	old := dl.clip
	if end := g.line.x + g.line.w; g.line.w > 0 && g.word < end + 4 do clip_push(dl, Rect{g.code.w > 0 ? g.code.x : g.line.x, g.line.y, max(1, g.word - 8 - (g.code.w > 0 ? g.code.x : g.line.x)), g.line.h}) // still opening
	if g.code.w > 0 {
		_, on, locked := mln_code_for(g.spec)
		mln_draw_code(dl, g.code.x - 3, box, on, on ? th.text : code_hot && !locked ? th.text_secondary : th.text_muted, g.code_short)
	}
	if g.line.w > 0 do mln_draw_line(dl, g.line, g.opts, g.n, cur, 1, th)
	dl.clip = old
	if g.word > 0 && !g.no_word do draw_text_centered_y(dl, effort_label(g.opts[cur]), g.word, Rect{g.word, box.y, MLN_WORD_W + 12, box.h}, MLN_PT, th.text_secondary, .Regular)
	_, modes, _ := mln_modes_for(g.spec)
	said := g.beside + measure_text(effort_label(g.opts[cur]), MLN_PT, .Regular)
	for r, m in g.modes do if r.w > 0 {
		on := m in modes
		x := r.x + MLN_MODE_GAP * 0.5
		if on {
			if g.n > 0 do x = said + MLN_MODE_GAP + (x - said - MLN_MODE_GAP) * o
			said += MLN_MODE_GAP + measure_text(mln_mode_label(g.spec, m), MLN_PT, .Regular)
		}
		start := dl.count
		draw_text_centered_y(dl, mln_mode_label(g.spec, m), x, Rect{x, box.y, r.w, box.h}, MLN_PT, on ? th.text : rect_contains(r, pt.x, pt.y) ? th.text_secondary : th.text_muted, .Regular)
		if !on do mln_fade(dl, start, o, 0)
	}
}

@(private = "file")
mln_rest :: proc(th: ^Theme) -> f32 {return theme_skin(th).chrome_material == .Flat ? MLN_REST : MLN_REST_SKIN}

// Returns the width it took.
@(private = "file")
mln_draw_name :: proc(dl: ^Draw_List, n: Model_Name, x0: f32, box: Rect, max_w: f32, col, dim: Color, th: ^Theme) -> (w: f32) {
	x, room := x0, max_w
	ver_w := len(n.ver) > 0 ? MLN_VER_GAP + measure_text(n.ver, MLN_PT, .Regular) : 0
	if room - ver_w < min(40, measure_text(n.name, MLN_PT, .Regular) - 1) do ver_w = 0 // the name is what it is known by
	w = draw_text_ellipsized(dl, n.name, x, box, max(0, room - ver_w), MLN_PT, col, .Regular)
	if ver_w > 0 {
		draw_text_centered_y(dl, n.ver, x + w + MLN_VER_GAP, box, MLN_PT, dim, .Regular)
		w += ver_w
	}
	return
}

// Levels as stops on a line, lit up to `k`.
@(private = "file")
mln_draw_line :: proc(dl: ^Draw_List, r: Rect, opts: [16]Effort_Level, n, k: int, a: f32, th: ^Theme) {
	apart := opts[n - 1] == .Persistent
	cell := r.w / f32(n)
	cy := math.round(r.y + r.h * 0.5)
	last := apart ? n - 2 : n - 1
	x0 := mln_stop_x(r, 0, cell)
	fade :: proc(c: Color, a: f32) -> Color {return {c[0], c[1], c[2], c[3] * a}}
	start := dl.count
	draw_rect(dl, Rect{x0, cy - 1, f32(last) * cell, 2}, fade(th.text_muted, 0.35), 1)
	for i in 0 ..= last do draw_rect(dl, Rect{mln_stop_x(r, i, cell) - 2, cy - 2, 4, 4}, mix_rgb(th.text_muted, surface_color(th, 1), 0.3, 1), 2)
	persist := apart && k == n - 1
	if at := persist ? last : k; at > 0 do draw_rect(dl, Rect{x0, cy - 1, f32(at) * cell, 2}, th.text, 1)
	if !persist do draw_rect(dl, Rect{x0 + f32(k) * cell - 5.5, cy - 5.5, 11, 11}, th.text, 5.5)
	if apart do draw_rect(dl, Rect{mln_stop_x(r, n - 1, cell) - 6.5, cy - 6.5, 13, 13}, {}, 6.5, persist ? th.text : fade(th.text_muted, 0.8), 2)
	mln_fade(dl, start, a, 0)
}

@(private = "file")
mln_draw_mark :: proc(dl: ^Draw_List, cx, cy: f32, logo: Logo_Kind, on: bool, th: ^Theme, badge := Account_Badge{}, pop: f32 = 1, ground := Color{}) {
	size := badge.on ? ACCT_LOGO : MLN_LOGO
	if logo == .None do draw_ui_icon(dl, .Terminal_Square, cx, cy, size, on ? th.text : th.text_muted)
	else do draw_agent_logo(dl, logo, cx, cy, size, on ? skin_logo_tone(th, agent_logo_tint(logo, th), true) : th.text_muted)
	if badge.on do acct_mark_draw(dl, badge, cx, cy, ground[3] > 0 ? ground : acct_ground(th), th, pop)
}

mln_fade :: proc(dl: ^Draw_List, from: i32, alpha, dy: f32) {
	if alpha >= 0.999 && dy == 0 do return
	for i in from ..< dl.count {
		q := &dl.quads[i]
		q.a *= alpha
		if q.kind < 21.5 || q.kind > 22.5 do q.border_a *= alpha // on a line piece it is a coordinate
		q.y += dy
	}
}

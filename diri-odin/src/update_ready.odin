package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// What the person sees once Sparkle has downloaded, verified and staged an update
// (sparkle_bridge.m). Without a staged update nothing here draws or runs.
//
//   Small       "Update ready", a quiet entry in the sidebar's footer, left of the gear
//   Open        the same words, grown out of that entry into a note above the footer: what a
//               restart means for the sessions, Restart, Later
//   Restarting  Restart was clicked; one line until the app quits
//   Failed      the app is still here UN_FAIL_AFTER later
//   Back        the updated app: "Updated", gone after UN_BACK_FOR or a click, which opens
//               What's New at that version (whats_new.odin)
//
// The note opens by itself once per update version, then only from the entry. It goes back into the
// entry on Later or after UN_OPEN_FOR with the window in front, and the update installs on quit.
// It lives in the sidebar because nothing else does there: web views are native views above the
// Metal layer and never reach it, and it can't cover a composer, a terminal or a question. The
// session list above it gets shorter; its rows don't move. With the sidebar hidden, the same words
// take one line in the pane's toolbar row.
//
// Restarting never ends agents or terminals: they live in the daemon, which the reopened app hands
// to the new build in place (daemon_handoff.odin, "hello").

when ODIN_OS == .Darwin {
	@(require) foreign import security "system:Security.framework" // sparkle_bridge.m: who signed the staged app
}

when NATIVE_PLATFORM {
	foreign import update_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign update_lib {
		diri_os_updater_staged       :: proc(out: [^]u8, cap: i32) -> i32 ---
		diri_os_updater_install_now  :: proc() ---
		diri_os_updater_warm         :: proc() --- // the staged app's first run, before the restart
		diri_os_updater_take_restart :: proc() -> bool --- // app menu › Restart to Update
		diri_os_announce             :: proc(text: cstring) --- // VoiceOver
	}
}

UPDATE_NOTE_DEV :: #config(UPDATE_NOTE_DEV, false) // update_note_dev.odin, scripts/update_note_dev_app.sh

UN_OPEN_AFTER :: 0.5  // the entry is in the footer this long before it opens
UN_OPEN_FOR   :: 30.0 // of a window in front, pointer elsewhere
UN_ASK_AFTER  :: 0.3  // Restart's press and "Restarting…" are seen before the app quits
UN_FAIL_AFTER    :: 10.0
UN_BACK_FOR      :: 5.0
UN_ROLLBACK_FOR  :: 12.0
UN_BACK_WAIT     :: 3.0  // for the daemon's word on what runs, after the app is back
UN_BACK_FRESH :: i64(15 * 60)

UN_PT     :: f32(12.0)
UN_LINE   :: f32(17.0)
UN_PAD    :: f32(12.0)
UN_BTN_FADE :: f32(0.12)
UN_BTN_H  :: f32(26.0)
UN_GAP    :: f32(6.0) // to the session list above
UN_RADIUS :: f32(14.0)

Un_Phase :: enum {
	None,
	Small,
	Open,
	Restarting,
	Failed,
	Back,
	Rolled_Back,
}

Un_Hit :: enum {
	None,
	Entry,
	Restart,
	Later,
	Dismiss, // a click anywhere on "Updated": it goes, and What's New opens
}

Update_Note :: struct {
	phase:      Un_Phase,
	ver:        [64]u8, // staged version
	ver_len:    int,
	shown:      [64]u8, // last version whose note was on screen (saved)
	shown_len:  int,
	since:      f64,    // when the phase began, or its clock last restarted
	asked:      bool,   // Restarting: the updater was told to go
	back_due:      bool,   // this launch follows a Restart that updated the app
	back_alive:    bool,   // sessions were running when the app came back
	back_wave:     bool,   // and the window was in front when Restart was asked for (update_wave.odin)
	back_r:        Rect,   // where "Updated" or rollback notice drew this frame ({} when it didn't)
	rollback_due:  bool,   // a transactional update rolled back; surface a single quiet notice
	rollback_cand: [64]u8, // candidate version that failed to start
	rollback_cand_len: int,
	rollback_prev: [64]u8, // restored known-good version
	rollback_prev_len: int,
	ask:           bool,   // not staged: it needs Install in Settings › About first (update_row.odin)
	about:      bool,   // the entry was clicked for that

	// Drawing
	grow:       Spring, // 0 = the entry, 1 = the note
	vis:        Spring, // 0 = nothing at all, 1 = on screen
	h:          Spring, // the note's height at grow 1
	face:       Un_Phase, // whose words are drawn
	prev:       Un_Phase,
	mix:        Spring, // 0 = prev's words, 1 = face's
	bar:        Spring, // the toolbar line (sidebar hidden)
	btn:        f32, // the buttons' fade: in over UN_BTN_FADE once they have room, out with the note
	btn_room:   f32, // what the last draw had room for, 0 to 1
	reduce:     bool,
	closed_r:   Rect,
	open_r:     Rect,
	restart_r:  Rect,
	later_r:    Rect,
	usage_w:    f32, // the usage summary's width without the entry beside it
	entry_w:    f32,
	usage_taken: f32, // 0 = it has all of that, 1 = the entry is beside it
	bar_slot:   Rect, // room left in the toolbar this frame
	press:      Un_Hit,
	press_sp:   Spring,
	path:       string, // "" = nothing saved (tests)
}

g_un: Update_Note
g_un_clock: f64 = -1 // headless renders and tests drive the clock

// ── State ────────────────────────────────────────────────────────────────────

Un_In :: struct {
	staged:   string, // "" = none
	ask:      bool,   // `staged` is only found: the entry opens Settings › About
	now:      f64,
	key:      bool, // the window is in front
	clear:    bool, // there's a place for it, and no press, drag or menu is under way there
	hover:    bool,
	settled:  bool, // the daemon said what runs
	alive:    bool, // something does
}

un_ver :: proc(n: ^Update_Note) -> string {return string(n.ver[:n.ver_len])}
un_was_shown :: proc(n: ^Update_Note) -> bool {return n.ver_len > 0 && string(n.shown[:n.shown_len]) == un_ver(n)}

un_enter :: proc(n: ^Update_Note, p: Un_Phase, now: f64) {
	n.phase = p
	n.since = now
	n.asked = false
	if p == .Open {
		n.shown = n.ver
		n.shown_len = n.ver_len
	}
}

// One frame. `wake` is when something happens by itself (0 = never); `install` tells the updater.
un_step :: proc(n: ^Update_Note, in_: Un_In) -> (wake: f64, install: bool) {
	if n.ask && len(in_.staged) == 0 { // gone from the feed, or a check is under way
		n.ver_len = 0
		if n.phase == .Small do un_enter(n, .None, in_.now)
	}
	n.ask = in_.ask
	if len(in_.staged) > 0 && in_.staged != un_ver(n) {
		n.ver_len = copy(n.ver[:], in_.staged)
		// A newer update over one whose note is open: same words, same note.
		if n.phase == .Open {
			n.shown = n.ver
			n.shown_len = n.ver_len
		}
	}
	left := proc(n: ^Update_Note, now, dur: f64) -> f64 {return max(0.001, dur - (now - n.since))}
	due := proc(n: ^Update_Note, now, dur: f64) -> bool {return now - n.since >= dur - 0.002}

	switch n.phase {
	case .None:
		if n.rollback_due {
			n.rollback_due = false
			un_enter(n, .Rolled_Back, in_.now)
			return UN_ROLLBACK_FOR, false
		}
		if n.back_due {
			if !in_.settled && in_.now < UN_BACK_WAIT do return UN_BACK_WAIT - in_.now, false
			n.back_due = false
			n.back_alive = in_.alive
			un_enter(n, .Back, in_.now)
			return UN_BACK_FOR, false
		}
		if n.ver_len == 0 do return 0, false
		un_enter(n, .Small, in_.now)
		return UN_OPEN_AFTER, false
	case .Small:
		if n.ask || un_was_shown(n) do return 0, false
		if !in_.key || !in_.clear { // wait for a better moment, then the same beat again
			n.since = in_.now
			return 0, false
		}
		if !due(n, in_.now, UN_OPEN_AFTER) do return left(n, in_.now, UN_OPEN_AFTER), false
		un_enter(n, .Open, in_.now)
		return UN_OPEN_FOR, false
	case .Open, .Failed:
		if !in_.key || in_.hover {
			n.since = in_.now
			return 0, false
		}
		if due(n, in_.now, UN_OPEN_FOR) {
			un_enter(n, .Small, in_.now)
			return 0, false
		}
		return left(n, in_.now, UN_OPEN_FOR), false
	case .Restarting:
		if !n.asked {
			if !due(n, in_.now, UN_ASK_AFTER) do return left(n, in_.now, UN_ASK_AFTER), false
			n.asked = true
			return left(n, in_.now, UN_FAIL_AFTER), true
		}
		if due(n, in_.now, UN_FAIL_AFTER) {
			un_enter(n, .Failed, in_.now)
			return UN_OPEN_FOR, false
		}
		return left(n, in_.now, UN_FAIL_AFTER), false
	case .Back: // nothing to decide: gone on time, whatever window is in front
		if due(n, in_.now, UN_BACK_FOR) {
			un_enter(n, .None, in_.now)
			return n.ver_len > 0 ? 0.5 : 0, false
		}
		return left(n, in_.now, UN_BACK_FOR), false
	case .Rolled_Back: // quiet notice: pauses while window is behind or hovered, leaves on time or click
		if !in_.key || in_.hover {
			n.since = in_.now
			return 0, false
		}
		if due(n, in_.now, UN_ROLLBACK_FOR) {
			un_enter(n, .None, in_.now)
			return n.ver_len > 0 ? 0.5 : 0, false
		}
		return left(n, in_.now, UN_ROLLBACK_FOR), false
	}
	return 0, false
}

un_act :: proc(n: ^Update_Note, hit: Un_Hit, now: f64) {
	if n.ask {
		n.about ||= n.phase == .Small && hit == .Entry
		return
	}
	#partial switch n.phase {
	case .Small:
		if hit == .Entry do un_enter(n, .Open, now)
		if hit == .Restart do un_enter(n, .Restarting, now) // ⌘K and the app menu
	case .Open, .Failed:
		if hit == .Restart do un_enter(n, .Restarting, now)
		if hit == .Later do un_enter(n, .Small, now)
	case .Back, .Rolled_Back:
		if hit == .Dismiss do un_enter(n, .None, now)
	}
}

// ── What survives the restart ────────────────────────────────────────────────
// update.json: {"shown":"2.0.1","restarting":"200","at":1796820000,"wave":true}. `restarting` is the
// build the person restarted from; the next launch says "Updated" only if it runs another one.
// `wave`: the window was in front then, so the new one arrives with the update's wave.

un_build_id :: proc(buf: []u8) -> string {
	when UPDATE_NOTE_DEV do return un_dev_build_id(buf)
	n := diri_os_app_build(raw_data(buf), i32(len(buf)))
	return n > 0 ? string(buf[:n]) : ""
}

un_save :: proc(n: ^Update_Note, restarting := "", wave := false) {
	if len(n.path) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"shown":`)
	json_write_str(&sb, string(n.shown[:n.shown_len]))
	if len(restarting) > 0 {
		strings.write_string(&sb, `,"restarting":`)
		json_write_str(&sb, restarting)
		fmt.sbprintf(&sb, `,"at":%d`, diri_now_unix())
		if wave do strings.write_string(&sb, `,"wave":true`)
	}
	strings.write_byte(&sb, '}')
	_ = os.write_entire_file(n.path, transmute([]u8)strings.to_string(sb))
}

un_load :: proc(n: ^Update_Note, path, build: string, now_unix: i64) {
	n.path = strings.clone(path)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	o, _ := v.(json.Object)
	n.shown_len = copy(n.shown[:], json_obj_str(o, "shown", ""))
	from := json_obj_str(o, "restarting", "")
	if len(from) == 0 do return
	un_save(n) // said once, whatever the outcome
	age := now_unix - json_obj_i64(o, "at", 0)
	if from == build || age < 0 || age > UN_BACK_FRESH do return
	n.back_due = true
	n.back_wave = json_obj_bool(o, "wave", false)
	// The window opens with "Updated" where the last one closed on "Restarting…".
	n.face = .Back
	n.prev = .Back
	n.grow = spring_init(1)
	n.vis = spring_init(1)
	n.mix = spring_init(1)
	n.bar = spring_init(1)
}

// Surfaces the single quiet rollback notice ("Update to vX.Y.Z didn't start cleanly — restored vA.B.C.").
update_note_show_rollback :: proc(n: ^Update_Note, candidate_ver, previous_ver: string) {
	if n == nil do return
	n.rollback_cand_len = copy(n.rollback_cand[:], candidate_ver)
	n.rollback_prev_len = copy(n.rollback_prev[:], previous_ver)
	n.rollback_due = true
	n.back_due = false
	n.face = .Rolled_Back
	n.prev = .Rolled_Back
	n.grow = spring_init(1)
	n.vis = spring_init(1)
	n.mix = spring_init(1)
	n.bar = spring_init(1)
}

update_note_init :: proc() {
	buf: [64]u8
	data_dir := diri_ensure_data_dir()
	un_load(&g_un, fmt.tprintf("%s/update.json", data_dir), un_build_id(buf[:]), diri_now_unix())
	if res, tx := update_tx_boot_recover(data_dir, context.allocator); res == .Rolled_Back {
		defer update_tx_destroy(&tx)
		if !tx.notice_shown {
			update_note_show_rollback(&g_un, tx.candidate_version, tx.previous_version)
		}
	}
	update_wave_init() // update_wave.odin
}

// ── App side ─────────────────────────────────────────────────────────────────

update_staged_version :: proc(buf: []u8) -> string {
	when UPDATE_NOTE_DEV do return un_dev_staged(buf)
	when ODIN_OS != .Darwin do return desk_staged_version(buf)
	if diri_os_updater_staged(nil, 0) <= 0 do return ""
	n := diri_os_updater_staged(raw_data(buf), i32(len(buf)))
	return string(buf[:max(0, n)])
}

update_staged :: proc() -> bool {return g_un.ver_len > 0 && !g_un.ask}

// ⌘K "Restart to update", and the same item in the app menu.
update_note_restart :: proc() {un_act(&g_un, .Restart, un_now(&g_app))}

@(private = "file")
un_now :: proc(app: ^App_State) -> f64 {return g_un_clock >= 0 ? g_un_clock : app.elapsed_sec}

@(private = "file")
un_sessions_alive :: proc(app: ^App_State) -> bool {
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_working(a) || a.needs_attention do return true
		if row_kind(a) != .Terminal do continue
		if ts := app_term_for_agent(app, i); ts != nil && !ts.exited do return true
	}
	return false
}

@(private = "file")
un_text :: proc(loc: Locale, p: Un_Phase, alive: bool) -> (title, body: string, buttons: bool) {
	switch p {
	case .None, .Small, .Open:
		return tr(loc, .Update_Ready), tr(loc, .Update_Ready_Body), true
	case .Restarting:
		return tr(loc, .Update_Restarting), "", false
	case .Failed:
		return tr(loc, .Update_Failed), tr(loc, .Update_Failed_Body), true
	case .Back: // with the version it runs now
		vbuf: [64]u8
		return fmt.tprintf(tr(loc, .Update_Done), updater_display_version(&g_app.updater, vbuf[:])), alive ? tr(loc, .Update_Done_Body) : "", false
	case .Rolled_Back:
		n := &g_un
		cand := string(n.rollback_cand[:n.rollback_cand_len])
		prev := string(n.rollback_prev[:n.rollback_prev_len])
		return "", update_tx_format_rollback_notice(loc, cand, prev, context.temp_allocator), false
	}
	return
}

@(private = "file")
un_note_height :: proc(loc: Locale, p: Un_Phase, alive: bool, w: f32) -> f32 {
	title, body, buttons := un_text(loc, p, alive)
	if len(title) == 0 && len(body) > 0 {
		_, bh := measure_text_wrapped(body, w - UN_PAD * 2, UN_PT, UN_LINE)
		return UN_PAD * 2 + bh
	}
	h := UN_PAD * 2 + UN_LINE - 2
	if len(body) > 0 {
		_, bh := measure_text_wrapped(body, w - UN_PAD * 2, UN_PT, UN_LINE)
		h += bh + 2
	}
	if buttons do h += UN_BTN_H + 10
	return h
}

// Once per frame, before the sidebar is laid out. `sidebar_w` is the width its rows get.
update_note_frame :: proc(app: ^App_State, sidebar_w, dt: f32) -> (anim: bool) {
	n := &g_un
	vbuf: [64]u8
	staged := update_staged_version(vbuf[:])
	ask := len(staged) == 0 && app.updater.sparkle_available && app.updater.status == .Update_Available
	if ask do staged = string(app.updater.version_buf[:app.updater.version_len])
	if len(staged) == 0 && n.phase == .None && !n.back_due && !n.rollback_due && n.vis.value <= 0 do return false

	now := un_now(app)
	mx, my := app.mouse_x, app.mouse_y
	in_bar := !app.sidebar_open && !app.sidebar_peeking
	bar_w := in_bar ? un_bar_width(app.locale, n.face == .None ? .Open : n.face, n.back_alive) : 0
	place := bar_w <= n.bar_slot.w
	under := in_bar ? Rect{n.bar_slot.x + n.bar_slot.w - bar_w, n.bar_slot.y, bar_w, n.bar_slot.h} : n.open_r
	key := diri_os_window_is_key()
	was := n.phase
	if diri_os_updater_take_restart() do un_act(n, .Restart, now)
	free := !layer_blocked(app, .Sheet)
	wake, install := un_step(n, Un_In {
		staged  = staged,
		ask     = ask,
		now     = now,
		key     = key && place && free,
		clear   = !app.mouse_down && !sb_drag_active(&app.sb_drag) && !app.resizing_sidebar && !rect_contains(under, mx, my),
		hover   = free && n.grow.value > 0.5 && rect_contains(under, mx, my),
		settled = daemon_client_connected(&app.client) && app.layout_store.restored && app.client.terms_version > 0,
		alive   = un_sessions_alive(app),
	})
	if n.phase != was do un_changed(app, was)
	if install {
		_ = daemon_client_turn_resume_mark_update(&app.client) // turn_resume.odin: mark live turns as planned update
		bbuf: [64]u8
		un_save(n, un_build_id(bbuf[:]), wave = key)
		when UPDATE_NOTE_DEV {if g_un_clock < 0 do un_dev_install()} else {when ODIN_OS == .Darwin {diri_os_updater_install_now()} else {desk_install_now()}}
	}
	if wake > 0 && g_un_clock < 0 do diri_os_request_render_after(f64(wake) * 1000 + 4)

	// Springs. Closing is quicker than opening and doesn't overshoot.
	face := n.phase == .Small || (n.phase == .None && n.face == .None) ? Un_Phase.Open : n.phase == .None ? n.face : n.phase
	if face != n.face {
		n.prev = n.face == .None ? face : n.face
		n.face = face
		n.mix = spring_init(n.prev == face ? 1 : 0)
		n.mix.target = 1
	}
	open := n.phase != .None && n.phase != .Small
	n.grow.target = open || n.back_due || n.rollback_due ? 1 : 0
	// After "Updated" or a rollback notice the note goes back down into the footer, then away.
	n.vis.target = n.phase != .None || n.back_due || n.rollback_due || n.grow.value > 0.12 ? 1 : 0
	n.h.target = un_note_height(app.locale, n.face, n.back_alive && !n.back_due, max(120, sidebar_w))
	if n.grow.value < 0.02 || n.h.value <= 0 do n.h = spring_init(n.h.target)
	n.bar.target = open && in_bar && place ? 1 : 0

	anim |= spring_step(&n.grow, dt, n.reduce ? 0.22 : open ? 0.46 : 0.30, n.reduce ? 0 : open ? 0.24 : 0.02)
	anim |= spring_step(&n.vis, dt, 0.18, 0)
	anim |= spring_step(&n.h, dt, 0.32, 0.02, eps = SPRING_EPS_PX)
	anim |= spring_step(&n.mix, dt, 0.24, 0)
	anim |= spring_step(&n.bar, dt, open ? 0.36 : 0.24, 0.02)
	n.btn = n.reduce ? n.btn_room : min(n.btn_room, n.btn + dt / UN_BTN_FADE)
	anim |= n.btn < n.btn_room
	n.btn_room = 0
	if n.press != .None {
		anim |= spring_step(&n.press_sp, dt, 0.10, 0)
		if n.press_sp.target == 0 && n.press_sp.value == 0 do n.press = .None
	}
	n.bar_slot, n.restart_r, n.later_r, n.back_r = {}, {}, {}, {} // whatever draws this frame sets them
	return anim
}

@(private = "file")
un_changed :: proc(app: ^App_State, was: Un_Phase) {
	n := &g_un
	n.reduce = g_un_clock < 0 && diri_os_reduce_motion() || g_un_force_reduce
	#partial switch n.phase {
	case .Open:
		un_save(n)
	case .Restarting:
		when ODIN_OS == .Darwin do diri_os_updater_warm()
	case .Back:
		whats_new_prefetch() // so a click on "Updated" finds the notes there
	case .None:
		if was == .Rolled_Back && len(n.path) > 0 {
			if slash := strings.last_index_byte(n.path, '/'); slash > 0 {
				update_tx_mark_notice_shown(n.path[:slash])
			}
		}
	}
	if n.phase == .None || n.phase == .Small do return
	title, body, _ := un_text(app.locale, n.phase, n.back_alive)
	if len(title) > 0 {
		diri_os_announce(fmt.ctprintf("%s. %s", strings.trim_suffix(title, "…"), body))
	} else if len(body) > 0 {
		diri_os_announce(fmt.ctprintf("%s", body))
	}
}

g_un_force_reduce: bool // headless renders

// ── Sidebar ──────────────────────────────────────────────────────────────────

// Takes the entry's room from the right of the usage summary, next to the gear, and the open
// note's height from the bottom of the session list (compute_sidebar_geom_in_box).
update_note_layout :: proc(sg: ^Sidebar_Geom, loc: Locale) {
	sg.update_r = {}
	n := &g_un
	n.usage_w, n.usage_taken, n.entry_w = sg.usage_r.w, 0, 0
	if n.vis.value <= 0 && n.phase == .None do return
	w := measure_text(tr(loc, .Update_Ready), UN_PT, .Regular) + 20
	x1 := (sg.mem_r.w > 0 ? sg.mem_r.x : sg.settings_r.x) - 4
	sg.update_r = Rect{x1 - w, sg.usage_r.y, w, sg.usage_r.h}
	taken := (1 - clamp(n.grow.value, 0, 1)) * clamp(n.vis.value, 0, 1)
	n.usage_w, n.usage_taken, n.entry_w = sg.usage_r.w, taken, w
	sg.usage_r.w = max(0, sg.usage_r.w - w * taken)
}

// The note is up from the footer, over the place the footer's tooltips use.
update_note_up :: proc() -> bool {return g_un.grow.value > 0.01 && g_un.vis.value > 0.01}

// The usage summary beside the entry. What doesn't fit goes whole, tokens first, then "Today",
// and the cost slides over: never a cut number. False when the footer draws it as usual.
update_note_usage_draw :: proc(dl: ^Draw_List, r: Rect, today, label: string, pt: f32, today_c, label_c: Color) -> bool {
	if g_un.vis.value <= 0 && !g_mem_pressure.visible do return false
	cost, rest := label, ""
	if i := strings.index(label, " ·"); i >= 0 do cost, rest = label[:i], label[i:]
	n := &g_un
	tw, cw, rw := measure_text(today, pt) + 7, measure_text(cost, pt, .Mono), measure_text(rest, pt, .Mono)
	// Decided by the two resting widths, so nothing rests half faded.
	part := proc(n: ^Update_Note, need: f32) -> f32 {
		beside: f32 = need <= n.usage_w - n.entry_w - 14 ? 1 : 0
		alone: f32 = need <= n.usage_w - 14 ? 1 : 0
		return un_mix(alone, beside, un_span(n.usage_taken, 0, 0.6))
	}
	ka, kr := part(n, tw + cw), part(n, tw + cw + rw)
	x := r.x + 8
	draw_text_centered_y(dl, today, x, r, pt, un_a(today_c, un_span(ka, 0.6, 1)))
	x += tw * ka
	draw_text_centered_y(dl, cost, x, r, pt, un_a(label_c, part(n, cw)), .Mono)
	if len(rest) > 0 do draw_text_centered_y(dl, rest, x + cw, r, pt, un_a(label_c, un_span(kr, 0.4, 1)), .Mono)
	return true
}

@(private = "file")
un_open_rect :: proc(sg: ^Sidebar_Geom) -> Rect {
	x := sg.footer_r.x + SBG_MARGIN
	return skin_sidebar_note_rect(Rect{x, sg.footer_r.y - g_un.h.value, sg.settings_r.x + sg.settings_r.w - x, g_un.h.value})
}

// Height the open note takes from the bottom of the session list.
update_note_list_inset :: proc() -> f32 {
	n := &g_un
	if n.vis.value <= 0 do return 0
	g := n.reduce ? (n.grow.target > 0.5 ? f32(1) : 0) : max(0, n.grow.value)
	return max(0, (n.h.value + skin_sidebar_note_gap() + UN_GAP) * g)
}

@(private = "file")
un_mix :: proc(a, b, t: f32) -> f32 {return a + (b - a) * t}
// 0 below a, 1 above b, eased at both ends.
@(private = "file")
un_span :: proc(t, a, b: f32) -> f32 {
	x := clamp((t - a) / (b - a), 0, 1)
	return x * x * (3 - 2 * x)
}
@(private = "file")
un_a :: proc(c: Color, a: f32) -> Color {return Color{c[0], c[1], c[2], c[3] * a}}

update_note_draw :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, th: ^Theme, loc: Locale, mx, my: f32, blocked: bool) {
	n := &g_un
	if sg.update_r.w <= 0 || n.vis.value <= 0.004 do return
	n.closed_r = sg.update_r
	n.open_r = un_open_rect(sg)
	C, P := n.closed_r, n.open_r
	if n.face == .Back || n.face == .Rolled_Back do n.back_r = P
	g, vis := n.grow.value, n.vis.value
	if n.reduce { // no travel: the entry and the note trade places
		if g < 0.999 && n.ver_len > 0 do un_draw_entry(dl, C, th, loc, mx, my, blocked || n.phase != .Small, vis * (1 - un_span(g, 0, 0.5)))
		if g > 0.001 do un_draw_words(dl, P, P.x + UN_PAD, P.y + UN_PAD - 1 + UN_LINE * 0.5, th, loc, mx, my, blocked, vis * un_span(g, 0.3, 1), 1)
		return
	}
	if g <= 0.001 {
		un_draw_entry(dl, C, th, loc, mx, my, blocked || n.phase != .Small, vis)
		return
	}
	// The entry's corner of the footer rises to the note's place first, then opens sideways, so it
	// never crosses the usage summary.
	across := un_span(g, 0.15, 0.85)
	up := un_span(g, 0, 0.45)
	top := un_mix(C.y, P.y, g)
	bot := max(top + UN_LINE, un_mix(C.y + C.h, P.y + P.h, up))
	x0 := un_mix(C.x, P.x, across)
	x1 := un_mix(C.x + C.w, P.x + P.w, across)
	r := Rect{x0, top, x1 - x0, bot - top}
	tx := un_mix(C.x + 10, P.x + UN_PAD, across)
	ty := un_mix(C.y + C.h * 0.5, r.y + UN_PAD - 1 + UN_LINE * 0.5, un_span(g, 0, 0.5))
	ty = min(ty, r.y + r.h - UN_LINE * 0.5 - 2) // the words ride up on the note's floor
	un_draw_words(dl, r, tx, ty, th, loc, mx, my, blocked, vis, g)
}

@(private = "file")
un_draw_entry :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, loc: Locale, mx, my: f32, blocked: bool, a: f32) {
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	hov := !blocked && rect_contains(r, mx, my)
	if hov do draw_rect(dl, r, un_a(th.hover_fill, a), 10.0)
	draw_text_ellipsized(dl, tr(loc, .Update_Ready), r.x + 10, r, r.w - 18, UN_PT, un_a(th.text, a))
}

// The note inside `r`, its title at (tx, ty centre). `g` fades in what the entry doesn't have.
@(private = "file")
un_draw_words :: proc(dl: ^Draw_List, r: Rect, tx, ty: f32, th: ^Theme, loc: Locale, mx, my: f32, blocked: bool, a, g: f32) {
	n := &g_un
	P := n.open_r
	if !skin_draw_card(dl, r, th, false, a * clamp(g * 3, 0, 1), un_mix(10, UN_RADIUS, clamp(g, 0, 1))) {
		draw_rect(dl, r, un_a(th.hover_fill, a * clamp(g * 3, 0, 1)), un_mix(10, UN_RADIUS, clamp(g, 0, 1)))
	}
	old := clip_push(dl, r)
	defer dl.clip = old

	m := clamp(n.mix.value, 0, 1)
	for pass in 0 ..< 2 {
		p := pass == 0 ? n.prev : n.face
		k := pass == 0 ? 1 - un_span(m, 0, 0.5) : un_span(m, 0.3, 1)
		if n.prev == n.face do k = pass == 0 ? 0 : 1
		if k <= 0.003 do continue
		title, body, buttons := un_text(loc, p, n.back_alive && !n.back_due)
		drift := pass == 0 ? -5 * (1 - k) : 5 * (1 - k) // old words leave upwards, new ones follow
		if n.reduce do drift = 0
		if len(title) > 0 {
			tb := Rect{r.x, ty - UN_LINE * 0.5 + drift, r.w, UN_LINE}
			draw_text_ellipsized(dl, title, tx, tb, max(0, P.w - UN_PAD - 4), UN_PT, un_a(th.text, a * k))
		}

		y := len(title) > 0 ? r.y + UN_PAD - 1 + UN_LINE + 2 : r.y + UN_PAD
		if len(body) > 0 {
			_, bh := measure_text_wrapped(body, P.w - UN_PAD * 2, UN_PT, UN_LINE)
			ba := len(title) > 0 ? un_span(g, 0.6, 1.0) * un_span(r.y + r.h - UN_PAD - (y + bh), -8, 0) : un_span(g, 0.3, 1.0)
			body_c := len(title) > 0 ? th.text_secondary : th.text
			draw_text_wrapped(dl, body, tx, y + drift + (n.reduce ? 0 : 6 * (1 - ba)), P.w - UN_PAD * 2, UN_PT, UN_LINE, un_a(body_c, a * k * ba))
		}
		if buttons { // on the note's floor, which stands still while its top rises
			_, bh := measure_text_wrapped(body, P.w - UN_PAD * 2, UN_PT, UN_LINE)
			by := r.y + r.h - UN_PAD - UN_BTN_H
			ga := un_span(g, 0.6, 0.9) * un_span(by - (y + bh), 3, 9) // nothing until they clear the text, however many lines it takes
			n.btn_room = max(n.btn_room, ga)
			if n.btn < ga && g_un_clock < 0 do diri_os_request_render()
			ga = min(ga, n.btn)
			live := pass == 1 && !blocked && ga > 0.5 && (n.phase == .Open || n.phase == .Failed)
			un_draw_buttons(dl, tx, by, P.w - UN_PAD * 2, UN_BTN_H, th, loc, mx, my, live, a * k * ga)
		}
	}
}

// Restart and Later, left to right. Returns the width used.
@(private = "file")
un_draw_buttons :: proc(dl: ^Draw_List, x, y, max_w, h: f32, th: ^Theme, loc: Locale, mx, my: f32, live: bool, a: f32) -> f32 {
	n := &g_un
	go, later := tr(loc, .Update_Go), tr(loc, .Update_Later)
	gw, lw := measure_text(go, UN_PT), measure_text(later, UN_PT)
	pad := clamp((max_w - gw - lw - 4) * 0.25, 4, 12)
	gr := Rect{x, y, gw + pad * 2, h}
	lr := Rect{gr.x + gr.w + 4, y, lw + pad * 2, h}
	if live do n.restart_r, n.later_r = gr, lr
	ghov, lhov := live && rect_contains(gr, mx, my), live && rect_contains(lr, mx, my)
	gp := n.press == .Restart ? n.press_sp.value : 0 // 1 while held
	lp := n.press == .Later ? n.press_sp.value : 0

	gs := rect_scale_center(gr, 1 - 0.04 * gp)
	if skin_draw_button(dl, gs, gs.h * 0.5, th, .Primary, ghov, n.press == .Restart, -1.0) {
		draw_text_center(dl, go, gr, UN_PT, un_a(skin_primary_btn_fg(th), a), .Medium)
	} else {
		fill := th.active_fill
		if ghov do fill = th.pressed_fill
		draw_rect(dl, gs, un_a(fill, a), gs.h * 0.5)
		draw_text_center(dl, go, gr, UN_PT, un_a(th.text, a))
	}
	ls := rect_scale_center(lr, 1 - 0.04 * lp)
	if !skin_draw_button(dl, ls, ls.h * 0.5, th, .Secondary, lhov, n.press == .Later, -1.0) {
		if lhov do draw_rect(dl, ls, un_a(th.hover_fill, a), ls.h * 0.5)
	}
	draw_text_center(dl, later, lr, UN_PT, un_a((lhov || theme_skin(th).button_style != .Flat) ? th.text : th.text_secondary, a))
	return lr.x + lr.w - x
}

// ── Toolbar line (sidebar hidden) ────────────────────────────────────────────

@(private = "file")
un_bar_width :: proc(loc: Locale, p: Un_Phase, alive: bool) -> f32 {
	title, body, buttons := un_text(loc, p, alive)
	w := len(title) > 0 ? measure_text(title, UN_PT) : 0
	if len(body) > 0 do w += (len(title) > 0 ? 8 : 0) + measure_text(body, UN_PT)
	if buttons do w += 10 + measure_text(tr(loc, .Update_Go), UN_PT) + measure_text(tr(loc, .Update_Later), UN_PT) + 24 * 2 + 4
	return w
}

// A pane's header offers the room between its title and its controls. Returns where the title now
// has to end.
update_note_toolbar_room :: proc(app: ^App_State, left, right, cy, title_min: f32) -> f32 {
	n := &g_un
	if n.vis.value <= 0 && n.phase == .None && !n.back_due && !n.rollback_due do return right
	if app.sidebar_open || sched_page_active(app) do return right // the schedules page covers this row
	n.bar_slot = Rect{left + title_min, cy - 13, max(0, right - left - title_min), 26}
	if n.bar.value <= 0.001 do return right
	return right - (un_bar_width(app.locale, n.face, n.back_alive) + 12) * clamp(n.bar.value, 0, 1)
}

update_note_toolbar_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, mx, my: f32, blocked: bool) {
	n := &g_un
	t := clamp(n.bar.value, 0, 1)
	if app.sidebar_open || n.bar_slot.w <= 0 || t <= 0.004 do return
	loc := app.locale
	w := un_bar_width(loc, n.face, n.back_alive)
	if w > n.bar_slot.w do return
	s := n.bar_slot
	r := Rect{s.x + s.w - w, s.y, w, s.h}
	if !n.reduce do r.x += 14 * (1 - t) // out from the sidebar's side
	if n.face == .Back || n.face == .Rolled_Back do n.back_r = r
	title, body, buttons := un_text(loc, n.face, n.back_alive)
	a := un_span(t, 0.2, 1)
	x := r.x
	if len(title) > 0 do x += draw_text_ellipsized(dl, title, r.x, r, w, UN_PT, un_a(th.text, a))
	if len(body) > 0 {
		gap := len(title) > 0 ? f32(8) : f32(0)
		bc := len(title) > 0 ? th.text_secondary : th.text
		x += gap + draw_text_ellipsized(dl, body, x + gap, r, w, UN_PT, un_a(bc, a))
	}
	if buttons {
		live := !blocked && t > 0.6 && (n.phase == .Open || n.phase == .Failed)
		_ = un_draw_buttons(dl, x + 10, r.y, 400, r.h, th, loc, mx, my, live, a)
	}
}

// ── Pointer ──────────────────────────────────────────────────────────────────

@(private = "file")
un_hit :: proc(x, y: f32) -> Un_Hit {
	n := &g_un
	#partial switch n.phase {
	case .Small:
		if n.grow.value < 0.3 && rect_contains(n.closed_r, x, y) do return .Entry
	case .Open, .Failed:
		if rect_contains(n.restart_r, x, y) do return .Restart
		if rect_contains(n.later_r, x, y) do return .Later
	case .Back, .Rolled_Back:
		if n.bar.value > 0.3 && n.back_r.w > 0 && rect_contains(n.back_r, x, y) do return .Dismiss // the toolbar's line
		if n.bar.value <= 0.3 && n.grow.value > 0.3 && rect_contains(n.open_r, x, y) do return .Dismiss
	}
	return .None
}

// The pointer is on "Updated", which opens What's New.
update_note_back_hover :: proc(x, y: f32) -> bool {return g_un.vis.value > 0.5 && un_hit(x, y) == .Dismiss}

// True when the press is the note's. Buttons act on release, so a press can be taken back.
update_note_mouse_down :: proc(app: ^App_State, sidebar_shown: bool, x, y: f32) -> bool {
	n := &g_un
	if app.beh.overlay_count > 0 || n.vis.value <= 0 do return false
	hit := un_hit(x, y)
	if hit == .Entry && !sidebar_shown do return false
	if hit == .Dismiss && !sidebar_shown && n.bar.value <= 0.3 do return false
	if hit != .None {
		n.press = hit
		n.press_sp.target = 1
		return true
	}
	return n.grow.value > 0.3 && sidebar_shown && rect_contains(n.open_r, x, y)
}

update_note_mouse_up :: proc(app: ^App_State, x, y: f32) {
	n := &g_un
	if n.press == .None do return
	hit := n.press
	was := n.phase
	if un_hit(x, y) == hit {
		un_act(n, hit, un_now(app))
		if hit == .Dismiss && was == .Back do whats_new_open(app, updater_current_version(&app.updater)) // whats_new.odin
	}
	n.press_sp.target = 0
	if n.phase != was do un_changed(app, was)
}

package diri

// The composer's model name, when its agent can't answer yet, says what to do and a click does it.
// Signed out, it reads "Sign in to Claude" and runs the CLI's own sign-in (model_sign_in). Not
// installed, it reads "Install Claude Code" and shows its maker's install command, which runs in a new
// terminal tab once asked to. Return in the box does the same and leaves the words where they are.
//
// After either, the CLI is looked at again while the person is away in the terminal and once more
// when they are back at the composer, so the chip moves on to the sign-in or the model by itself.
// A chat on a host, or a new one going there, doesn't use this computer's CLIs: nothing changes there.

import "core:os"
import "core:strings"

Chip_Need :: enum u8 {None, Sign_In, Install}

ID_INSTALL_CONFIRM :: Widget_Id(195)

CHIP_W_S         :: f32(0.2)  // the chip widening or narrowing to its new words
CHIP_WATCH_S     :: f64(600)  // how long after a click the CLI is looked at again
CHIP_RECHECK_S   :: f64(15)   // back at the composer: the CLI is asked at most this often

@(private = "file")
g_chip: struct {
	w:          Spring, // the live chip's width, as the footer beside it sees it
	has:        bool,
	need:       Chip_Need,
	watch:      Agent_Provider,
	watch_till: f64, // 0 = not watching
	shown:      bool, // the composer was on screen last frame
	asked_at:   f64,
	install:    Agent_Provider, // the confirm's
	ok_r, no_r: Rect,
}

// Tests only: the width eases as in the app (it snaps by default), and what a click or Return did
// (tests never open a terminal or run an installer).
g_chip_motion: bool
g_chip_acted: struct {prov: Agent_Provider, need: Chip_Need, n: int, cmd: string}

// What the composer's chip asks for, for a model of `p`.
chip_need_for :: proc(app: ^App_State, p: Agent_Provider) -> Chip_Need {
	if p != .Claude && p != .Codex && p != .Gemini do return .None // no sign-in or install of their own here
	if !chip_runs_here(app) do return .None
	#partial switch model_provider_status(p) {
	case .Signed_Out:  return .Sign_In
	case .Unavailable: return chip_install_agent(p) != nil ? .Install : .None
	}
	return .None
}

// Whether the composer's next message runs on this computer.
@(private = "file")
chip_runs_here :: proc(app: ^App_State) -> bool {
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		live := app_active_store_thread(app)
		return live == nil || len(live.host) == 0
	}
	return ckm_host() < 0 // remote_checkout.odin
}

// The maker's install entry for `p` (remote_install.odin), whose command is shown and run.
@(private = "file")
chip_install_agent :: proc(p: Agent_Provider) -> ^Acp_Agent_Manifest {
	id := ""
	#partial switch p {
	case .Claude: id = "claude"
	case .Codex:  id = "codex"
	case .Gemini: id = "agy"
	}
	return host_agent_at(host_agent_index(id))
}

chip_install_command :: proc(p: Agent_Provider) -> string {
	m := chip_install_agent(p)
	if m == nil do return ""
	return ODIN_OS == .Windows ? m.win : m.install
}

// The chip's words, and the shorter ones for a narrow window.
chip_need_text :: proc(p: Agent_Provider, need: Chip_Need) -> (full, short: string) {
	switch need {
	case .None:
	case .Sign_In: return strings.concatenate({"Sign in to ", model_provider_title(p)}, context.temp_allocator), "Sign in" // as the model line's row says it
	case .Install:
		if m := chip_install_agent(p); m != nil do return strings.concatenate({"Install ", m.name}, context.temp_allocator), "Install"
	}
	return "", ""
}

// The words that fit in `room`, and their width.
chip_need_fit :: proc(p: Agent_Provider, need: Chip_Need, room: f32) -> (text: string, w: f32) {
	full, short := chip_need_text(p, need)
	if w = measure_text(full, MLN_PT, .Regular); w <= room do return full, w
	if need == .Install { // "Install Claude": the logo beside it says the rest
		mid := strings.concatenate({"Install ", model_provider_title(p)}, context.temp_allocator)
		if w = measure_text(mid, MLN_PT, .Regular); w <= room do return mid, w
	}
	if w = measure_text(short, MLN_PT, .Regular); w <= room do return short, w
	return short, max(0, room)
}

// The live chip's width on its way to `w`: a new need eases it there, so what stands to its right
// slides over rather than jumping. Another model or another window size is taken at once, as before.
chip_eased_w :: proc(need: Chip_Need, w: f32) -> f32 {
	c := &g_chip
	if !c.has || !chip_motion() {
		c.w, c.has, c.need = spring_init(w), true, need
		return w
	}
	if need != c.need {
		c.need = need
		c.w.target = w
	} else if c.w.target != w {
		if c.w.value == c.w.target do c.w = spring_init(w)
		else do c.w.target = w
	}
	return c.w.value
}

// The chip is easing to its new words: they are uncovered as it widens, not cut short.
chip_settling :: proc() -> bool {return g_chip.has && g_chip.w.value != g_chip.w.target}

@(private = "file")
chip_motion :: proc() -> bool {
	when ODIN_TEST {return g_chip_motion} else {return !diri_os_reduce_motion()}
}

// Once a frame. `shown`: the composer is on screen.
chip_need_tick :: proc(app: ^App_State, shown: bool, dt: f32) -> (anim: bool) {
	c := &g_chip
	if c.has do anim = spring_step(&c.w, dt, CHIP_W_S, 0, 0.25)
	if c.watch_till > 0 {
		now := app.elapsed_sec
		if now > c.watch_till || chip_need_for(app, c.watch) == .None {
			c.watch_till = 0
		} else {
			back := shown && !c.shown // back from the terminal
			if back && now - c.asked_at >= CHIP_RECHECK_S {
				c.asked_at = now
				models_look_again(c.watch, true) // model_refresh.odin
			} else do models_look_again(c.watch, false)
			when !ODIN_TEST do diri_os_request_render_after(f64(MODEL_LOOK_SECS) * 1000 + 50)
		}
	}
	c.shown = shown
	return
}

// A press on the composer's chip. False: it is the model's, and the model line opens.
chip_need_click :: proc(app: ^App_State, spec: Model_Spec) -> bool {
	need := chip_need_for(app, spec.provider)
	if need == .None do return false
	chip_need_act(app, spec.provider, need)
	return true
}

// Return in the box while the agent can't answer: the words stay, and the chip's action starts.
// A turn already running, or a message to another agent, goes as before.
chip_need_stops_send :: proc(app: ^App_State, text: string) -> bool {
	if app != &g_app do return false
	spec := model_current(app)
	need := chip_need_for(app, spec.provider)
	if need == .None do return false
	if live := app_active_store_thread(app); live != nil && live.running do return false
	if len(mention_extract_targets(text, context.temp_allocator)) > 0 do return false
	chip_need_act(app, spec.provider, need)
	return true
}

@(private = "file")
chip_need_act :: proc(app: ^App_State, p: Agent_Provider, need: Chip_Need) {
	c := &g_chip
	c.watch, c.watch_till, c.asked_at = p, app.elapsed_sec + CHIP_WATCH_S, app.elapsed_sec
	switch need {
	case .None:
	case .Sign_In:
		when ODIN_TEST {
			g_chip_acted = {p, need, g_chip_acted.n + 1, ""}
			return
		}
		model_sign_in(app, p) // model_catalog.odin
	case .Install:
		c.install = p
		if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_INSTALL_CONFIRM, kind = .Modal, initial_focus_id = ID_INSTALL_CONFIRM}) {
			trigger_overlay_entrance(app)
		}
	}
}

// ── The install question ────────────────────────────────────────────────────

CHIP_CMD_PT :: f32(12.5)
CHIP_CMD_LH :: f32(18)

@(private = "file")
chip_confirm_title :: proc() -> string {
	m := chip_install_agent(g_chip.install)
	return m != nil ? strings.concatenate({"Install ", m.name, "?"}, context.temp_allocator) : ""
}

@(private = "file")
chip_confirm_w :: proc(width: f32) -> f32 {
	return min(width - 48, max(380, measure_text(chip_install_command(g_chip.install), CHIP_CMD_PT, .Mono) + 40))
}

// Once per frame, so the dialog follows the window.
chip_confirm_layout :: proc(app: ^App_State, width, height: f32) {
	if !behavior_is_open(&app.beh, ID_INSTALL_CONFIRM) do return
	w := min(chip_confirm_w(width), 560)
	lines, cmd_h := measure_text_wrapped(chip_install_command(g_chip.install), w - 40, CHIP_CMD_PT, CHIP_CMD_LH, .Mono)
	_ = lines
	h := 18 + 22 + 10 + cmd_h + 8 + 20 + 18 + 30 + 18
	behavior_set_overlay_bounds(&app.beh, ID_INSTALL_CONFIRM, Rect{(width - w) * 0.5, (height - h) * 0.42, w, h})
}

chip_confirm_draw :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, width, height, sc, mx, my: f32, top: bool) {
	c := &g_chip
	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	dr := rect_scale_center(r, sc)
	draw_surface(dl, dr, 5, 16.0, th, 3)
	old := clip_push(dl, dr)
	defer dl.clip = old
	x, tw := r.x + 20, r.w - 40
	y := r.y + 18
	draw_text_ellipsized(dl, chip_confirm_title(), x, Rect{x, y, tw, 22}, tw, 15.0, skin_task_title_color(th), .Medium)
	y += 22 + 10
	// The command in full: it is what runs, so nothing of it is cut.
	y += draw_text_wrapped(dl, chip_install_command(c.install), x, y, tw, CHIP_CMD_PT, CHIP_CMD_LH, th.text, .Mono) + 8
	draw_text_ellipsized(dl, "It runs in a new terminal tab.", x, Rect{x, y, tw, 20}, tw, 13.0, th.text_secondary, .Regular)
	ok, no := "Install", "Cancel"
	ok_w := max(72, measure_text(ok, 12.5, .Regular) + 30)
	no_w := max(72, measure_text(no, 12.5, .Regular) + 30)
	by := r.y + r.h - 14 - 28
	skin_draw_dialog_footer(dl, dr, by - 11, th)
	c.ok_r = Rect{r.x + r.w - 18 - ok_w, by, ok_w, 28}
	c.no_r = Rect{c.ok_r.x - 8 - no_w, by, no_w, 28}
	draw_ff_button(dl, c.no_r, no, .Outline, th, .Compact, top && rect_contains(c.no_r, mx, my), false, false)
	draw_ff_button(dl, c.ok_r, ok, .Primary, th, .Compact, top && rect_contains(c.ok_r, mx, my), false, false)
}

chip_confirm_on_top :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_INSTALL_CONFIRM
}

chip_confirm_click :: proc(app: ^App_State, x, y: f32) {
	if rect_contains(g_chip.ok_r, x, y) {
		chip_install_run(app)
	} else if rect_contains(g_chip.no_r, x, y) {
		_, _ = behavior_dismiss_top(&app.beh)
	}
}

// While the question is up it takes every key: Return installs, Esc leaves things as they are.
chip_confirm_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !chip_confirm_on_top(app) do return false
	if ev.key == .Enter {
		chip_install_run(app)
	} else if ev.key == .Escape {
		_, _ = behavior_dismiss_top(&app.beh)
	}
	return true
}

// The command, typed into a new terminal tab in the home folder.
@(private = "file")
chip_install_run :: proc(app: ^App_State) {
	cmd := chip_install_command(g_chip.install)
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	if len(cmd) == 0 do return
	g_chip.watch, g_chip.watch_till, g_chip.asked_at = g_chip.install, app.elapsed_sec + CHIP_WATCH_S, app.elapsed_sec
	when ODIN_TEST {
		g_chip_acted = {g_chip.install, .Install, g_chip_acted.n + 1, cmd}
		return
	}
	home := os.get_env(ODIN_OS == .Windows ? "USERPROFILE" : "HOME", context.temp_allocator)
	idx := create_terminal_session(app, -1, .Shell, home)
	if idx < 0 do return
	if ts := ensure_terminal_spawned(app, idx); ts != nil do term_write_str(ts, strings.concatenate({cmd, "\r"}, context.temp_allocator))
}

package diri

import "core:fmt"
import "core:math"

// ── Settings › Help: spacious, 1:1 Diri feature showcase ─────────────────────
// Every section puts one real Diri component or flow front and center directly
// on the Settings pane, at full readable scale with generous breathing room.

HELP_TOPIC_GAP   :: f32(44.0)
HELP_TITLE_PT    :: f32(13.5)
HELP_TITLE_LINE  :: f32(20.0)
HELP_BODY_PT     :: f32(12.5)
HELP_BODY_LINE   :: f32(18.5)

@(private = "file")
HELP_JUMP_LABELS := [Help_Topic_Id]string{
	.Chats        = "Chats",
	.Approvals    = "Approvals",
	.Agents       = "Agents",
	.Splits       = "Splits",
	.Canvas       = "Canvas",
	.Launch_Ring  = "Launch ring",
	.Terminals    = "Terminals",
	.Changes      = "Changes",
	.Notes        = "Notes",
	.Browser      = "Browser",
	.Computer_Use = "Computer use",
	.Automations  = "Automations",
	.Mcp          = "MCP",
	.Remote       = "Remote",
	.Privacy      = "Privacy",
}

// ── Top-level Settings › Help page ───────────────────────────────────────────

help_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (anim: bool) {
	h := &g_help
	help_state_init(h)
	h.reduce = help_reduce_motion()
	h.pane = pane
	if g_help_clock >= 0 {
		h.elapsed = g_help_clock
	} else {
		h.elapsed += f64(clamp(dt, 0, 0.05))
	}

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	h.vp = vp
	live := live && rect_contains(vp, mx, my)
	x := pane.x + 28.0
	w := max(f32(340.0), pane.w - 56.0)
	y0 := pane.y + 68.0
	y := y0 - scroll_shown(sa)
	content_origin := y

	// Clear transient hit rects before drawing this frame.
	h.jump_r = {}
	h.comp_target_r, h.comp_model_r, h.comp_perm_r, h.comp_followup_r, h.comp_mic_r = {}, {}, {}, {}, {}
	h.comp_effort_r = {}
	h.ask_hit = {}
	h.ask_reset_r = {}
	h.agent_chip_r = {}
	h.agent_fold_r = {}
	h.split_tabs_r, h.row_tabs_r = {}, {}
	h.canvas_toggle_r = {}
	h.canvas_tile_r = {}
	h.ring_disc_r = {}
	h.diff_tabs_r, h.diff_stage_r, h.diff_plus_r, h.diff_add_r = {}, {}, {}, {}
	h.note_check_r = {}
	h.note_slash_r = {}
	h.markup_btn_r = {}
	h.markup_add_r = {}
	h.event_tabs_r = {}
	h.event_reply_r = {}
	h.mcp_switch_r = {}
	h.env_tabs_r, h.sandbox_net_r = {}, {}
	h.privacy_switch_r, h.privacy_pill_r, h.secret_chip_r = {}, {}, {}
	h.after_keys_r, h.after_whats_new_r, h.after_welcome_r, h.after_docs_r = {}, {}, {}, {}

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	// Intro + quiet wrapping topic jump links.
	intro := "Run coding agents, shells, notes, diffs, and automations in one workspace. Every showcase below is interactive and leaves your real sessions untouched."
	y = help_draw_body(dl, x, y, w, intro, th)
	y += 14.0
	y = help_draw_jump_strip(dl, h, x, y, w, th, mx, my, live)
	y += 34.0

	k_new   := help_key(.Session_New, ODIN_OS == .Darwin ? "⌘T" : "Ctrl+T")
	k_term  := help_key(.Terminal_New, ODIN_OS == .Darwin ? "⌘J" : "Ctrl+J")
	k_tsess := help_key(.Terminal_New_Session, ODIN_OS == .Darwin ? "⇧⌘J" : "Ctrl+Shift+J")
	k_split := help_key(.Pane_Split_Right, ODIN_OS == .Darwin ? "⌘D" : "Ctrl+D")
	k_down  := help_key(.Pane_Split_Down, ODIN_OS == .Darwin ? "⇧⌘D" : "Ctrl+Shift+D")
	k_big   := help_key(.Pane_Big, ODIN_OS == .Darwin ? "⇧⌘⏎" : "Ctrl+Shift+Enter")
	k_pal   := help_key(.Palette_Open, ODIN_OS == .Darwin ? "⌘K" : "Ctrl+K")
	k_hist  := help_key(.History_Open, ODIN_OS == .Darwin ? "⌘Y" : "Ctrl+Y")
	k_reop  := help_key(.Session_Reopen, ODIN_OS == .Darwin ? "⇧⌘T" : "Ctrl+Shift+T")
	k_canv  := help_key(.Canvas_Out, ODIN_OS == .Darwin ? "⌥⌘-" : "Ctrl+Alt+-")
	k_note  := help_key(.Note_New, ODIN_OS == .Darwin ? "⇧⌘N" : "Ctrl+Shift+N")
	k_brow  := help_key(.Browser_New, ODIN_OS == .Darwin ? "⇧⌘B" : "Ctrl+Shift+B")
	k_priv  := help_key(.Privacy_Mode, ODIN_OS == .Darwin ? "⇧⌘H" : "Ctrl+Shift+H")
	k_theme := help_key(.Theme_Toggle, ODIN_OS == .Darwin ? "⇧⌘L" : "Ctrl+Shift+L")
	k_flip  := help_key(.Sidebar_Flip, ODIN_OS == .Darwin ? "⌘\\" : "Ctrl+\\")
	k_keys  := help_key(.Settings_Keyboard, ODIN_OS == .Darwin ? "⌘/" : "Ctrl+/")
	k_find  := help_key(.Chat_Find, ODIN_OS == .Darwin ? "⌘F" : "Ctrl+F")
	k_steer := ODIN_OS == .Darwin ? "⌘⏎" : "Ctrl+Enter"

	// 1. Chats and composer (real 1:1 Diri home composer)
	h.topic_y[.Chats] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Chats and composer",
		fmt.tprintf(
			"Press %s to start a chat in any folder, git worktree, remote host, or sandbox. Pick a model and reasoning effort, attach files or dictate, and queue or steer (%s) follow-ups while the agent works. Click any control below to try it.",
			k_new, k_steer,
		),
		th,
	)
	a1: bool
	y, a1 = help_stage_composer(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a1
	y += HELP_TOPIC_GAP

	// 2. Approvals and turn checkpoints (real draw_ff_ask_card)
	h.topic_y[.Approvals] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Approvals and checkpoints",
		"In Auto or Ask first mode, commands and edits pause above the composer so you can allow once, always allow for the project, or deny with a note. Every turn saves a non-destructive git checkpoint so hovering a message lets you revert both files and conversation.",
		th,
	)
	a2: bool
	y, a2 = help_stage_approvals(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a2
	y += HELP_TOPIC_GAP

	// 3. Agents and multi-agent work
	h.topic_y[.Agents] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Agents and multi-agent work",
		"Run Claude Code, Codex, Gemini, Cursor, OpenCode, and 16 more CLIs on your own accounts. Type @ to tag another agent or file right in a thread, or let an agent spawn child sessions nested under it in the sidebar. Per-agent defaults live under General, Agents.",
		th,
	)
	a3: bool
	y, a3 = help_stage_agents(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a3
	y += HELP_TOPIC_GAP

	// 4. Sessions, sidebar and splits
	h.topic_y[.Splits] = y - content_origin
	swipe_note := ODIN_OS == .Darwin ? " Two-finger swipe a row right to mark unread, or left to close." : ""
	y = help_draw_topic_head(
		dl, x, y, w,
		"Sessions, sidebar and splits",
		fmt.tprintf(
			"Sessions group by project with live status, snooze, settle, pin, and multi-select.%s Split up to six panes with %s or %s, drag rows to pane edges, maximize with %s, search everything with %s, or browse history with %s and reopen with %s.",
			swipe_note, k_split, k_down, k_big, k_pal, k_hist, k_reop,
		),
		th,
	)
	a4: bool
	y, a4 = help_stage_splits(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a4
	y += HELP_TOPIC_GAP

	// 5. Canvas (full-width spatial overview)
	h.topic_y[.Canvas] = y - content_origin
	pinch_note := ODIN_OS == .Darwin ? "Pinch out with two fingers or press" : "Press"
	y = help_draw_topic_head(
		dl, x, y, w,
		"Canvas",
		fmt.tprintf(
			"%s %s to zoom out to every open session grouped into draggable project islands. Click any tile to fly straight back into that session.",
			pinch_note, k_canv,
		),
		th,
	)
	a5: bool
	y, a5 = help_stage_canvas(dl, h, x, y, w, vp, th, mx, my, live, dt, k_canv)
	anim |= a5
	y += HELP_TOPIC_GAP

	// 6. Launch ring (real analytical GPU SDF at real app scale)
	h.topic_y[.Launch_Ring] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Launch ring",
		fmt.tprintf(
			"Tap %s for a new session, or hold it past a quarter second to open the radial launch ring under your pointer. Flick toward a chat, installed agent, shell, note, or browser and release to open it. Hover or click a slice below.",
			k_new,
		),
		th,
	)
	a6: bool
	y, a6 = help_stage_launch_ring(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a6
	y += HELP_TOPIC_GAP

	// 7. Terminals
	h.topic_y[.Terminals] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Terminals",
		fmt.tprintf(
			"Open a split shell beside any chat with %s, or a full tab with %s. Diri detects working and waiting status for 20+ TUI agents, alerts when long commands finish, accepts dropped files and screenshots, searches history with %s, and keeps shells alive across restarts.",
			k_term, k_tsess, k_find,
		),
		th,
	)
	a7: bool
	y, a7 = help_stage_terminals(dl, h, x, y, w, vp, th)
	anim |= a7
	y += HELP_TOPIC_GAP

	// 8. Changes, worktrees and pull requests
	h.topic_y[.Changes] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Changes, worktrees and pull requests",
		"Open Changes from the top-right branch button to inspect Last turn, Uncommitted, or Branch diffs in split or unified view. Stage or discard hunks, add inline review comments straight into your prompt, isolate branches in git worktrees with automatic cleanup, and track GitHub PR checks.",
		th,
	)
	a8: bool
	y, a8 = help_stage_changes(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a8
	y += HELP_TOPIC_GAP

	// 9. Notes
	h.topic_y[.Notes] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Notes",
		fmt.tprintf(
			"Press %s for a block-based markdown note right beside your chats. Type / for headings, to-do lists, toggles, code blocks, tables, and equations. Agents can read, append, and check off items live while you write.",
			k_note,
		),
		th,
	)
	a9: bool
	y, a9 = help_stage_notes(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a9
	y += HELP_TOPIC_GAP

	// 10. Browser and page markup
	h.topic_y[.Browser] = y - content_origin
	brow_copy: string
	if HAS_BROWSER {
		brow_copy = fmt.tprintf(
			"Press %s to open a built-in browser that lists your running local dev servers and imports cookies on demand. Freeze any page to pick elements, draw boxes or arrows, and attach the marked-up screenshot and DOM selector straight to chat.",
			k_brow,
		)
	} else {
		brow_copy = "On macOS, Diri includes a built-in side-by-side browser for local dev servers with freeze-and-markup annotations that attach screenshots and element metadata to chat."
	}
	y = help_draw_topic_head(dl, x, y, w, "Browser and page markup", brow_copy, th)
	a10: bool
	y, a10 = help_stage_browser(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a10
	y += HELP_TOPIC_GAP

	// 11. Computer use (cua-rim style macOS window + Phone pane)
	h.topic_y[.Computer_Use] = y - content_origin
	cua_copy: string
	if HAS_COMPUTER_USE {
		cua_copy = "Let agents browse sites in background tabs (clean Chromium or your signed-in browser via extension) or drive Mac apps and embedded iOS Simulator and iPhone Mirroring panes while your own pointer stays free."
	} else {
		cua_copy = "On macOS, Computer use lets agents browse in background tabs or drive Mac apps and embedded iOS Simulator panes while your own pointer stays free."
	}
	y = help_draw_topic_head(dl, x, y, w, "Computer use", cua_copy, th)
	a11: bool
	y, a11 = help_stage_computer_use(dl, h, x, y, w, vp, th)
	anim |= a11
	y += HELP_TOPIC_GAP

	// 12. Schedules and events
	h.topic_y[.Automations] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Schedules and events",
		"Type a time in the composer (such as every weekday at 9, check CI) to schedule recurring runs that reuse one session and can wake a sleeping Mac. Under Events, trigger agents from Slack, GitHub, Linear, Sentry, Vercel, webhooks, local folders, git, or failing commands, with Untrusted framing and approval before external replies.",
		th,
	)
	a12: bool
	y, a12 = help_stage_schedules_events(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a12
	y += HELP_TOPIC_GAP

	// 13. MCP servers and built-in tools
	h.topic_y[.Mcp] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"MCP servers and built-in tools",
		"Every local agent receives 36+ built-in Diri tools automatically (sessions, splits, notes, browser, schedules, events) without editing config files. Type /mcp in any chat or open MCP servers to connect GitHub, Linear, Slack, or Notion once and share them across every agent.",
		th,
	)
	a13: bool
	y, a13 = help_stage_mcp(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a13
	y += HELP_TOPIC_GAP

	// 14. Remote machines, Cloud and sandboxes
	h.topic_y[.Remote] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Remote machines, Cloud and sandboxes",
		fmt.tprintf(
			"Connect Linux, macOS, or Windows machines over SSH or Tailscale (%s, Connect a host) so sessions survive sleep, with live CPU and memory stats and Wake on LAN. Run Claude on Anthropic's servers with Cloud, or isolate agents in local Apple Container and Tart microVMs under Sandboxes.",
			k_pal,
		),
		th,
	)
	a14: bool
	y, a14 = help_stage_remote_sandboxes(dl, h, x, y, w, vp, th, mx, my, live, dt)
	anim |= a14
	y += HELP_TOPIC_GAP

	// 15. Privacy, accounts, iPhone and customization
	h.topic_y[.Privacy] = y - content_origin
	y = help_draw_topic_head(
		dl, x, y, w,
		"Privacy, accounts and iPhone",
		fmt.tprintf(
			"Toggle Privacy mode (%s) to mask paths, emails, and secrets while screen sharing; pasted API keys automatically save to local 0600 files. Add multiple Claude or Codex accounts with automatic limit failover, pair the iPhone app over Tailscale, switch themes (%s) or sidebar side (%s), rebind keys (%s), and export a full backup from General.",
			k_priv, k_theme, k_flip, k_keys,
		),
		th,
	)
	a15: bool
	y, a15 = help_stage_privacy_accounts(dl, h, x, y, w, vp, th, mx, my, live)
	anim |= a15
	y += HELP_TOPIC_GAP

	// Go further (clean native Settings rows)
	y = help_draw_afterwards(dl, h, app, x, y, w, th, mx, my, live, k_keys)

	dl.fade = old_fade
	dl.clip = old_clip

	sa.content_h = y + 28.0 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	return draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt) || anim
}

// ── Typography & jump strip helpers ──────────────────────────────────────────

@(private = "file")
help_draw_body :: proc(dl: ^Draw_List, x, y, w: f32, text: string, th: ^Theme) -> f32 {
	_, bh := measure_text_wrapped(text, w, HELP_BODY_PT, HELP_BODY_LINE, .Regular)
	draw_text_wrapped(dl, text, x, y, w, HELP_BODY_PT, HELP_BODY_LINE, th.text_muted, .Regular)
	return y + bh
}

help_draw_topic_head :: proc(dl: ^Draw_List, x, y, w: f32, title, body: string, th: ^Theme) -> f32 {
	draw_text_ellipsized(dl, title, x, Rect{x, y, w, HELP_TITLE_LINE}, w, HELP_TITLE_PT, th.text, .Medium)
	cy := y + HELP_TITLE_LINE + 4.0
	if len(body) > 0 {
		cy = help_draw_body(dl, x, cy, w, body, th)
	}
	return cy + 16.0
}

// Quiet wrapping text links; first link on each line aligns flush with x.
@(private = "file")
help_draw_jump_strip :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	pad_x: f32 = 8.0
	cx := x - pad_x
	cy := y
	row_h: f32 = 26.0
	gap_x: f32 = 2.0
	gap_y: f32 = 4.0
	for id in Help_Topic_Id {
		lbl := HELP_JUMP_LABELS[id]
		tw := measure_text(lbl, 12.5, .Regular)
		bw := tw + pad_x * 2
		if cx > x - pad_x && cx + bw > x + w + pad_x {
			cx = x - pad_x
			cy += row_h + gap_y
		}
		r := Rect{cx, cy, bw, row_h}
		h.jump_r[id] = r
		hov := live && rect_contains(r, mx, my)
		if hov {
			draw_rect(dl, r, th.hover_fill, row_h * 0.5)
		}
		draw_text_center(dl, lbl, r, 12.5, hov ? th.text : th.text_muted, .Regular)
		cx += bw + gap_x
	}
	return cy + row_h
}

// ── 1. Chats and 1:1 Diri home composer ──────────────────────────────────────

@(private = "file")
help_stage_composer :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	visible := help_rect_intersects(Rect{x, y, w, 174.0}, vp)
	if h.comp_dictating && visible && !h.reduce do anim = true

	// Project & checkout pills directly above the composer (matching home-send/dark-home.png!)
	cy := y
	proj_w := measure_text("shop", 12.5, .Regular) + 38.0
	draw_rect(dl, Rect{x, cy, proj_w, 28.0}, th.hover_fill, 14.0, th.border, 1.0)
	draw_ui_icon(dl, .Folder, x + 15.0, cy + 14.0, 12.5, th.text_muted)
	draw_text_centered_y(dl, "shop", x + 28.0, Rect{x + 28.0, cy, proj_w - 34.0, 28.0}, 12.5, th.text, .Regular)

	targets := [3]struct {
		lbl:  string,
		icon: UI_Icon,
	}{
		{"Local", .Laptop},
		{"New worktree", .Git_Branch_02},
		{"Sandbox", .Package},
	}
	tg := targets[clamp(h.comp_target, 0, 2)]
	tg_w := measure_text(tg.lbl, 12.5, .Regular) + 56.0
	h.comp_target_r = Rect{x + proj_w + 8.0, cy, tg_w, 28.0}
	thov := live && rect_contains(h.comp_target_r, mx, my)
	draw_rect(dl, h.comp_target_r, thov ? th.active_fill : th.hover_fill, 14.0, thov ? th.border_strong : th.border, 1.0)
	draw_ui_icon(dl, tg.icon, h.comp_target_r.x + 15.0, cy + 14.0, 12.5, th.text_secondary)
	draw_text_centered_y(dl, tg.lbl, h.comp_target_r.x + 28.0, h.comp_target_r, 12.5, th.text, .Regular)
	draw_chevron_down(dl, h.comp_target_r.x + h.comp_target_r.w - 14.0, cy + 14.0, th.text_muted, false)

	// Spacious 1:1 Diri composer box floating directly on the Settings pane (22pt radius!)
	cy += 38.0
	box_h: f32 = 96.0
	box := Rect{x, cy, w, box_h}
	help_surface(dl, box, th, 20.0)
	if h.comp_dictating {
		draw_rect(dl, box, Color{}, 20.0, th.border_strong, 1.0)
	}

	// Top writing line inside composer
	if h.comp_dictating {
		draw_ui_icon(dl, .Microphone_01, box.x + 22.0, box.y + 28.0, 14.5, th.status_waiting)
		draw_text_centered_y(dl, "Listening", box.x + 38.0, Rect{box.x + 38.0, box.y + 14.0, 80.0, 28.0}, 14.0, th.text, .Regular)
		help_draw_voice_wave(dl, Rect{box.x + 114.0, box.y + 14.0, 150.0, 28.0}, h.elapsed, h.reduce, th)
	} else {
		perm_lines := [4]string{
			"Auto mode asks only before risky actions.",
			"Ask first confirms every edit and shell command.",
			"Plan explores read-only before changing any files.",
			"Full access runs edits and commands without pausing.",
		}
		draw_text_ellipsized(dl, perm_lines[clamp(h.comp_perm, 0, 3)], box.x + 18.0, Rect{box.x + 18.0, box.y + 14.0, box.w - 76.0, 26.0}, box.w - 76.0, 14.5, th.text, .Regular)
	}

	// Bottom row inside composer: model, effort track, permissions, follow-up, mic, send circle
	ctrl_y := box.y + box.h - 40.0
	ctrl_h: f32 = 30.0
	agents := [3]struct {
		name: string,
		logo: Logo_Kind,
	}{
		{"Claude Opus", .Claude},
		{"Codex", .Codex},
		{"Gemini", .Gemini},
	}
	ag := agents[clamp(h.comp_agent, 0, 2)]
	mw := measure_text(ag.name, 13.0, .Regular) + 38.0
	h.comp_model_r = Rect{box.x + 12.0, ctrl_y, mw, ctrl_h}
	mhov := live && rect_contains(h.comp_model_r, mx, my)
	if mhov do draw_rect(dl, h.comp_model_r, th.hover_fill, ctrl_h * 0.5)
	draw_agent_logo(dl, ag.logo, h.comp_model_r.x + 15.0, ctrl_y + ctrl_h * 0.5, 13.5, agent_logo_tint(ag.logo, th))
	draw_text_centered_y(dl, ag.name, h.comp_model_r.x + 28.0, h.comp_model_r, 13.0, th.text, .Regular)

	// Reasoning effort track + label
	eff_r := Rect{h.comp_model_r.x + h.comp_model_r.w + 10.0, ctrl_y, 84.0, ctrl_h}
	help_draw_effort_line(dl, eff_r, h.comp_effort, th, &h.comp_effort_r)
	eff_names := [4]string{"Low", "Medium", "High", "Max"}
	eff_x := eff_r.x + eff_r.w + 6.0
	draw_text_centered_y(dl, eff_names[clamp(h.comp_effort, 0, 3)], eff_x, Rect{eff_x, ctrl_y, 56.0, ctrl_h}, 12.5, th.text_muted, .Regular)

	// Permissions trigger
	perm_names := [4]string{"Auto", "Ask first", "Plan", "Full access"}
	plbl := perm_names[clamp(h.comp_perm, 0, 3)]
	pw := measure_text(plbl, 12.5, .Regular) + 26.0
	h.comp_perm_r = Rect{eff_x + 62.0, ctrl_y + 1.0, pw, 28.0}
	help_draw_pill(dl, h.comp_perm_r, plbl, true, live && rect_contains(h.comp_perm_r, mx, my), th)

	// Queue / Steer toggle
	flbl := h.comp_queue ? "Queue" : "Steer"
	fw := measure_text(flbl, 12.5, .Regular) + 38.0
	h.comp_followup_r = Rect{h.comp_perm_r.x + h.comp_perm_r.w + 8.0, ctrl_y + 1.0, fw, 28.0}
	help_draw_pill(dl, h.comp_followup_r, flbl, false, live && rect_contains(h.comp_followup_r, mx, my), th, h.comp_queue ? .List_Plus : .Corner_Up_Right)

	// Right side: Mic button + Circular Send button (exact home-send/dark-home.png!)
	send_r := Rect{box.x + box.w - 42.0, ctrl_y, 30.0, 30.0}
	draw_rect(dl, send_r, th.primary_bg, 15.0)
	draw_arrow_up_icon(dl, send_r.x + 15.0, send_r.y + 15.0, th.primary_fg)

	h.comp_mic_r = Rect{send_r.x - 36.0, ctrl_y, 30.0, 30.0}
	mic_hov := live && rect_contains(h.comp_mic_r, mx, my)
	if h.comp_dictating {
		draw_rect(dl, h.comp_mic_r, th.active_fill, 15.0, th.border_strong, 1.0)
	} else if mic_hov {
		draw_rect(dl, h.comp_mic_r, th.hover_fill, 15.0)
	}
	draw_ui_icon(dl, .Microphone_01, h.comp_mic_r.x + 15.0, h.comp_mic_r.y + 15.0, 14.0, h.comp_dictating ? th.text : th.text_secondary)

	// Quiet caption under composer naming what's clickable
	cap_y := box.y + box.h + 10.0
	draw_text_ellipsized(dl, "Click the checkout chip, model, effort stops, permissions, Queue, or microphone above.", x, Rect{x, cap_y, w, 18.0}, w, 12.0, th.text_muted, .Regular)

	return cap_y + 20.0, anim
}

// ── 2. Approvals (real draw_ff_ask_card from ff_ask_card.odin!) ──────────────

@(private = "file")
help_stage_approvals :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	if h.ask_choice != 0 {
		// Calm confirmation bar with Reset button (same single-surface restraint).
		bar := Rect{x, y, w, 54.0}
		help_surface(dl, bar, th, 14.0)
		msgs := [4]string{
			"",
			"Allowed once. The command ran and the turn continued.",
			"Saved under General, Always allowed for this project.",
			"Denied. The agent stopped and waited for your note.",
		}
		col := h.ask_choice == 3 ? th.text_muted : th.status_active
		draw_status_circle(dl, bar.x + 20.0, bar.y + 27.0, true, col)
		rw := help_btn_w("Show approval again")
		draw_text_ellipsized(dl, msgs[clamp(h.ask_choice, 0, 3)], bar.x + 34.0, bar, max(60.0, bar.w - rw - 52.0), 13.5, th.text, .Regular)
		h.ask_reset_r = Rect{bar.x + bar.w - rw - 12.0, bar.y + 12.0, rw, 30.0}
		draw_ff_button(dl, h.ask_reset_r, "Show approval again", .Outline, th, .Compact, live && rect_contains(h.ask_reset_r, mx, my), false, false)
		return y + bar.h, false
	}

	opts := [3]FF_Ask_Option{
		{title = "Allow once"},
		{title = "Always allow Bash in shop"},
		{title = "Deny"},
	}
	spec := FF_Ask_Spec{
		header         = "Run a command",
		title          = "Run checkout tests",
		preview_kind   = .Code,
		preview_text   = "npm test -- checkout.spec.ts",
		preview_lang   = .Shell,
		preview_prefix = "$ ",
		options        = opts[:],
		compact        = true,
		hide_keys      = false,
	}
	card_h := ff_ask_card_height(&spec, w)
	card_r := Rect{x, y, w, card_h}
	visible := help_rect_intersects(card_r, vp)
	hit, a := draw_ff_ask_card(dl, card_r, &spec, &h.ask_anim, th, mx, my, !live, visible ? dt : 0, 8800)
	h.ask_hit = hit
	return y + card_h, visible && a
}

// ── 3. Agents and multi-agent work ───────────────────────────────────────────

@(private = "file")
help_stage_agents :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	visible := help_rect_intersects(Rect{x, y, w, 252.0}, vp)
	if visible && !h.reduce do anim = true

	agents := [6]struct {
		name: string,
		logo: Logo_Kind,
		role: string,
	}{
		{"Claude", .Claude, "Full chat, approvals, remote hosts, Cloud, and Code Mode"},
		{"Codex", .Codex, "Full chat, approvals, remote hosts, and reasoning effort"},
		{"Gemini", .Gemini, "Full chat, approvals, and remote hosts via Antigravity"},
		{"Cursor", .Cursor, "Local chat and terminal agent"},
		{"OpenCode", .OpenCode, "Local chat and terminal agent with built-in MCP tools"},
		{"Pi", .Pi, "Terminal agent with live working and completion detection"},
	}

	// Clean row of interactive agent pills directly on the pane
	cx := x
	cy := y
	for ag, i in agents {
		bw := measure_text(ag.name, 12.5, .Regular) + 38.0
		if cx + bw > x + w do break
		r := Rect{cx, cy, bw, 30.0}
		h.agent_chip_r[i] = r
		sel := h.agent_pick == i
		hov := live && rect_contains(r, mx, my)
		draw_rect(dl, r, sel ? th.active_fill : (hov ? th.hover_fill : Color{}), 15.0, sel ? th.border_strong : th.border, 1.0)
		draw_agent_logo(dl, ag.logo, r.x + 15.0, r.y + 15.0, 13.0, agent_logo_tint(ag.logo, th))
		draw_text_centered_y(dl, ag.name, r.x + 28.0, r, 12.5, (sel || hov) ? th.text : th.text_secondary, .Regular)
		cx += bw + 8.0
	}
	cy += 38.0
	draw_text_ellipsized(dl, agents[clamp(h.agent_pick, 0, 5)].role, x, Rect{x, cy, w, 20.0}, w, 12.5, th.text_muted, .Regular)
	cy += 28.0

	// Single clean surface showing parent/child nesting + inline @ mention reply
	box_h := h.agent_tree_open ? f32(198.0) : f32(124.0)
	box := Rect{x, cy, w, box_h}
	help_surface(dl, box, th, 14.0)

	// Parent session row (real 36pt height, click to fold/unfold child agents)
	h.agent_fold_r = Rect{box.x + 12.0, box.y + 12.0, box.w - 24.0, 36.0}
	fhov := live && rect_contains(h.agent_fold_r, mx, my)
	draw_rect(dl, h.agent_fold_r, fhov ? th.active_fill : th.hover_fill, 18.0)
	draw_ui_icon(dl, h.agent_tree_open ? .Chevron_Down : .Chevron_Right, h.agent_fold_r.x + 14.0, h.agent_fold_r.y + 18.0, 11.5, th.text_muted)
	draw_agent_logo(dl, .Claude, h.agent_fold_r.x + 32.0, h.agent_fold_r.y + 18.0, 13.5, agent_logo_tint(.Claude, th))
	draw_text_ellipsized(dl, "Refactor auth (2 child sessions)", h.agent_fold_r.x + 48.0, h.agent_fold_r, h.agent_fold_r.w - 86.0, 13.5, th.text, .Regular)
	draw_working_mark(dl, h.agent_fold_r.x + h.agent_fold_r.w - 18.0, h.agent_fold_r.y + 18.0, h.elapsed, th.text_secondary, 1.0, false)

	ry := h.agent_fold_r.y + 42.0
	if h.agent_tree_open {
		draw_rect(dl, Rect{box.x + 26.0, ry + 4.0, 1.0, 68.0}, th.border_strong)
		help_draw_sidebar_row(dl, Rect{box.x + 36.0, ry, box.w - 48.0, 34.0}, "Codex, write token refresh tests", .Codex, UI_Icon(-1), false, 1, h.elapsed, th)
		help_draw_sidebar_row(dl, Rect{box.x + 36.0, ry + 38.0, box.w - 48.0, 34.0}, "Gemini, security review", .Gemini, UI_Icon(-1), false, 3, h.elapsed, th)
		ry += 80.0
	}

	// Clean hairline + inline @Codex reply preview
	draw_rect(dl, Rect{box.x + 16.0, ry + 2.0, box.w - 32.0, 1.0}, th.border)
	ry += 12.0
	draw_agent_logo(dl, .Codex, box.x + 26.0, ry + 11.0, 13.0, agent_logo_tint(.Codex, th))
	draw_text_ellipsized(dl, "@Codex replied in thread", box.x + 40.0, Rect{box.x + 40.0, ry, box.w - 56.0, 22.0}, box.w - 56.0, 12.5, theme_tok(th, .Link), .Medium)
	draw_text_ellipsized(dl, "Adding a mutex around refresh_token prevents parallel 401 retries from revoking the session.", box.x + 18.0, Rect{box.x + 18.0, ry + 24.0, box.w - 36.0, 22.0}, box.w - 36.0, 13.0, th.text_secondary, .Regular)

	return box.y + box.h, anim
}

// ── 4. Sessions, sidebar and splits ──────────────────────────────────────────

@(private = "file")
help_stage_splits :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	_ = mx; _ = my; _ = live
	visible := help_rect_intersects(Rect{x, y, w, 316.0}, vp)
	if visible && !h.reduce && h.row_state == 0 do anim = true

	// Gliding Fluid Functionalism segmented control for split layout
	split_opts := [4]string{"Single", "Side by side", "Three panes", "Maximize"}
	h.split_tabs_r = Rect{x, y, min(w, 420.0), 34.0}
	anim |= help_draw_segmented(dl, h.split_tabs_r, split_opts[:], h.split_mode, &h.split_tab_sp, h.reduce, visible, dt, th)

	// Spacious full-width split workspace directly on the Settings pane (NO outer wrapper!)
	ws_r := Rect{x, y + 46.0, w, 168.0}
	draw_pane :: proc(dl: ^Draw_List, r: Rect, title, line1, line2: string, logo: Logo_Kind, icon: UI_Icon, dark_term: bool, th: ^Theme) {
		if dark_term {
			term_bg := th.dark ? Color{0.06, 0.06, 0.07, 1} : Color{0.12, 0.12, 0.14, 1}
			draw_rect(dl, r, term_bg, 12.0, th.border, 1.0)
		} else {
			help_surface(dl, r, th, 12.0)
		}
		fg := dark_term ? Color{0.93, 0.93, 0.95, 1} : th.text
		sub := dark_term ? Color{0.62, 0.62, 0.66, 1} : th.text_secondary
		if logo != .None {
			draw_agent_logo(dl, logo, r.x + 18.0, r.y + 19.0, 13.0, agent_logo_tint(logo, th))
		} else {
			draw_ui_icon(dl, icon, r.x + 18.0, r.y + 19.0, 13.0, sub)
		}
		draw_text_ellipsized(dl, title, r.x + 32.0, Rect{r.x + 32.0, r.y + 8.0, r.w - 44.0, 22.0}, r.w - 44.0, 13.0, fg, .Medium)
		draw_rect(dl, Rect{r.x + 12.0, r.y + 36.0, r.w - 24.0, 1.0}, dark_term ? Color{1, 1, 1, 0.10} : th.border)
		if dark_term {
			draw_text_ellipsized(dl, line1, r.x + 14.0, Rect{r.x + 14.0, r.y + 46.0, r.w - 28.0, 20.0}, r.w - 28.0, 12.5, theme_tok(th, .Link), .Mono)
			draw_text_ellipsized(dl, line2, r.x + 14.0, Rect{r.x + 14.0, r.y + 68.0, r.w - 28.0, 20.0}, r.w - 28.0, 12.5, th.status_active, .Mono)
		} else {
			draw_text_ellipsized(dl, line1, r.x + 14.0, Rect{r.x + 14.0, r.y + 46.0, r.w - 28.0, 20.0}, r.w - 28.0, 13.0, fg, .Regular)
			draw_text_ellipsized(dl, line2, r.x + 14.0, Rect{r.x + 14.0, r.y + 70.0, r.w - 28.0, 20.0}, r.w - 28.0, 12.5, sub, .Regular)
		}
	}

	gap: f32 = 10.0
	switch h.split_mode {
	case 0:
		draw_pane(dl, ws_r, "Billing API", "Updated invoice webhook verification to use constant-time compare.", "All 14 checkout tests pass.", .Claude, UI_Icon(-1), false, th)
	case 1:
		pw := (ws_r.w - gap) * 0.5
		draw_pane(dl, Rect{ws_r.x, ws_r.y, pw, ws_r.h}, "Billing API", "Running tests in the split shell.", "All 14 tests pass.", .Claude, UI_Icon(-1), false, th)
		draw_pane(dl, Rect{ws_r.x + pw + gap, ws_r.y, pw, ws_r.h}, "Terminal", "$ npm test", "14 passed (0.4s)", .None, .Terminal_Square, true, th)
	case 2:
		pw := (ws_r.w - gap) * 0.5
		ph := (ws_r.h - gap) * 0.5
		draw_pane(dl, Rect{ws_r.x, ws_r.y, pw, ws_r.h}, "Billing API", "Running tests in the split shell.", "Tracking progress in Notes.", .Claude, UI_Icon(-1), false, th)
		draw_pane(dl, Rect{ws_r.x + pw + gap, ws_r.y, pw, ph}, "Terminal", "$ npm test", "14 passed", .None, .Terminal_Square, true, th)
		draw_pane(dl, Rect{ws_r.x + pw + gap, ws_r.y + ph + gap, pw, ph}, "Release notes", "Check webhook signatures", "", .None, .File_06, false, th)
	case 3:
		draw_pane(dl, ws_r, "Billing API (maximized)", "Double-click any pane header or press the maximize shortcut to focus one pane temporarily.", "Press again to restore your split layout.", .Claude, UI_Icon(-1), false, th)
	}

	// Interactive real 36pt Diri sidebar row triage preview directly underneath
	ry := ws_r.y + ws_r.h + 18.0
	triage_opts := [5]string{"Working", "Needs you", "Done", "Snoozed", "Settled"}
	h.row_tabs_r = Rect{x, ry, min(w, 480.0), 34.0}
	anim |= help_draw_segmented(dl, h.row_tabs_r, triage_opts[:], h.row_state, &h.row_tab_sp, h.reduce, visible, dt, th)

	row_r := Rect{x, ry + 44.0, min(w, 340.0), 36.0}
	help_draw_sidebar_row(dl, row_r, "Fix the login race", .Claude, UI_Icon(-1), h.row_state != 1, h.row_state + 1, h.elapsed, th)

	return row_r.y + row_r.h, anim
}

// ── 5. Canvas (full-width spatial overview) ──────────────────────────────────

@(private = "file")
help_stage_canvas :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32, k_canv: string) -> (end_y: f32, anim: bool) {
	stage_h: f32 = 246.0
	visible := help_rect_intersects(Rect{x, y, w, stage_h + 40.0}, vp)

	// Top action row: zoom button flush-left (matching Diri Settings pages)
	t_lbl := h.canvas_out ? fmt.tprintf("Zoom into session (%s)", k_canv) : fmt.tprintf("Zoom out to all sessions (%s)", k_canv)
	tw := help_btn_w(t_lbl)
	h.canvas_toggle_r = Rect{x, y, tw, 30.0}
	draw_ff_button(dl, h.canvas_toggle_r, t_lbl, .Outline, th, .Compact, live && rect_contains(h.canvas_toggle_r, mx, my), false, false)

	h.canvas_zoom_sp.target = h.canvas_out ? 1.0 : 0.0
	if h.reduce {
		h.canvas_zoom_sp = spring_init(h.canvas_zoom_sp.target)
	} else if visible {
		anim |= spring_step(&h.canvas_zoom_sp, dt, 0.24)
	}
	z := clamp(h.canvas_zoom_sp.value, 0, 1)

	area := Rect{x, y + 42.0, w, stage_h}
	help_surface(dl, area, th, 14.0)
	old_clip := clip_push(dl, rect_inset(area, 1.0))

	tiles := [4]struct {
		name: string,
		sub:  string,
		logo: Logo_Kind,
		icon: UI_Icon,
	}{
		{"Fix checkout", "Updated button width and tests", .Claude, UI_Icon(-1)},
		{"dev server", "localhost:3000 ready", .None, .Terminal_Square},
		{"Auth tests", "14 passing, 0 failed", .Codex, UI_Icon(-1)},
		{"Release plan", "2 of 3 items complete", .None, .File_06},
	}

	pad: f32 = 16.0
	isl_gap: f32 = 14.0
	isl_w := (area.w - pad * 2 - isl_gap) * 0.5
	isl_h := area.h - pad * 2

	if z > 0.04 {
		isl_names := [2]string{"shop", "api"}
		for name, ii in isl_names {
			ir := Rect{area.x + pad + f32(ii) * (isl_w + isl_gap), area.y + pad, isl_w, isl_h}
			draw_rect(dl, ir, help_alpha(th.hover_fill, z * 0.55), 12.0, help_alpha(th.border, z), 1.0)
			draw_text_ellipsized(dl, name, ir.x + 14.0, Rect{ir.x + 14.0, ir.y + 8.0, ir.w - 28.0, 20.0}, ir.w - 28.0, 12.5, help_alpha(th.text_muted, z), .Medium)
		}
	}

	for ti, i in tiles {
		isl := i / 2
		row := i % 2
		tx := area.x + pad + f32(isl) * (isl_w + isl_gap) + 10.0
		ty := area.y + pad + 34.0 + f32(row) * 84.0
		tile_r := Rect{tx, ty, isl_w - 20.0, 74.0}
		full_r := Rect{area.x + 14.0, area.y + 14.0, area.w - 28.0, area.h - 28.0}
		is_focus := i == h.canvas_focus
		r := is_focus ? Rect{
			help_mix(full_r.x, tile_r.x, z),
			help_mix(full_r.y, tile_r.y, z),
			help_mix(full_r.w, tile_r.w, z),
			help_mix(full_r.h, tile_r.h, z),
		} : tile_r
		a := is_focus ? f32(1.0) : z
		if a <= 0.02 do continue
		h.canvas_tile_r[i] = r
		hov := live && z > 0.5 && rect_contains(r, mx, my)
		bg := th.dark ? surface_color(th, 2) : surface_color(th, 4)
		border := (is_focus || hov) ? theme_tok(th, .Link) : th.border
		draw_rect(dl, r, help_alpha(bg, a), 10.0, help_alpha(border, a), (is_focus || hov) ? 1.5 : 1.0)
		if ti.logo != .None {
			draw_agent_logo(dl, ti.logo, r.x + 18.0, r.y + 21.0, 13.5, help_alpha(agent_logo_tint(ti.logo, th), a))
		} else {
			draw_ui_icon(dl, ti.icon, r.x + 18.0, r.y + 21.0, 13.5, help_alpha(th.text_secondary, a))
		}
		draw_text_ellipsized(dl, ti.name, r.x + 34.0, Rect{r.x + 34.0, r.y + 10.0, r.w - 46.0, 22.0}, r.w - 46.0, 13.5, help_alpha(th.text, a), .Medium)
		draw_text_ellipsized(dl, ti.sub, r.x + 14.0, Rect{r.x + 14.0, r.y + 38.0, r.w - 28.0, 20.0}, r.w - 28.0, 12.5, help_alpha(th.text_secondary, a), .Regular)
	}
	dl.clip = old_clip

	return area.y + area.h, anim
}

// ── 6. Launch ring (full app-scale analytical GPU SDF wheel in open space) ───

@(private = "file")
help_stage_launch_ring :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	// Launch Ring floats directly on the Settings canvas (no box around the wheel).
	stage_h: f32 = 248.0
	stage := Rect{x, y, w, stage_h}
	visible := help_rect_intersects(stage, vp)

	ring_items := [6]struct {
		label: string,
		desc:  string,
		logo:  Logo_Kind,
		icon:  UI_Icon,
	}{
		{"New chat", "Start a chat in the current project", .None, .Message_Chat_Circle},
		{"Claude", "Open a Claude Code session", .Claude, UI_Icon(-1)},
		{"Codex", "Open a Codex session", .Codex, UI_Icon(-1)},
		{"Terminal", "Open a shell in the current folder", .None, .Terminal_Square},
		{"Notes", "Create a shared markdown note", .None, .File_06},
		{"Browser", "Open a side-by-side preview browser", .None, .Globe_02},
	}

	r_out: f32 = 102.0
	r_hub: f32 = 40.0
	rim_w: f32 = 5.0
	rcx := x + w * 0.5
	rcy := y + 114.0
	h.ring_center = {rcx, rcy}
	h.ring_radius = r_out
	h.ring_disc_r = Rect{rcx - r_out, rcy - r_out, r_out * 2, r_out * 2}

	dx, dy := mx - rcx, my - rcy
	dist := math.sqrt(dx * dx + dy * dy)
	in_ring := live && dist >= r_hub * 0.5 && dist <= r_out + 18.0
	sel := 0
	if in_ring {
		turn := ring_turn_of(dx, dy)
		sel = int(math.floor(turn * f32(len(ring_items)) + 0.5)) % len(ring_items)
	} else if h.ring_locked >= 0 {
		sel = h.ring_locked % len(ring_items)
	} else if h.reduce {
		sel = 1
	} else {
		sel = int(math.floor(h.elapsed / 1.5)) % len(ring_items)
		if visible do anim = true
	}

	target_turn := f32(sel) / f32(len(ring_items))
	if !h.ring_angle_init || h.reduce {
		h.ring_angle_sp = spring_init(target_turn)
		h.ring_angle_init = true
	} else {
		cur := h.ring_angle_sp.value - math.floor(h.ring_angle_sp.value)
		delta := ring_turn_delta(cur, target_turn)
		h.ring_angle_sp.target = h.ring_angle_sp.value + delta
		if visible {
			anim |= spring_step(&h.ring_angle_sp, dt, 0.14)
		}
	}
	sel_turn := h.ring_angle_sp.value - math.floor(h.ring_angle_sp.value)
	track_col := th.dark ? surface_color(th, 2) : surface_color(th, 5)
	if !th.dark {
		draw_shadow(dl, h.ring_disc_r, r_out, 18.0, 5.0, Color{0, 0, 0, 0.08})
	}
	ring_draw_wheel_sdf(dl, rcx, rcy, r_out, r_hub, rim_w, track_col, 1.0, len(ring_items), sel_turn, 1.0, sel_turn, th.dark, false)

	mark_r := (r_out - rim_w + r_hub) * 0.5
	for it, i in ring_items {
		ang := f32(i) / f32(len(ring_items)) * math.TAU
		ix := rcx + mark_r * math.sin(ang)
		iy := rcy - mark_r * math.cos(ang)
		ic := i == sel ? th.text : th.text_secondary
		if it.logo != .None {
			c := agent_logo_tint(it.logo, th)
			if i != sel do c[3] *= 0.70
			draw_agent_logo(dl, it.logo, ix, iy, 16.5, c)
		} else {
			draw_ui_icon(dl, it.icon, ix, iy, 16.5, ic)
		}
	}
	lbl_box := Rect{rcx - r_hub + 4.0, rcy - 10.0, (r_hub - 4.0) * 2, 20.0}
	draw_text_center(dl, ring_items[sel].label, lbl_box, 12.0, th.text, .Medium)

	// Centered quiet description underneath the ring
	draw_text_center(dl, ring_items[sel].desc, Rect{x + 20.0, y + stage_h - 30.0, w - 40.0, 20.0}, 12.5, th.text_muted, .Regular)

	return y + stage_h, anim
}

// ── 7. Terminals (single spacious dark terminal window) ──────────────────────

@(private = "file")
help_stage_terminals :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme) -> (end_y: f32, anim: bool) {
	term_h: f32 = 188.0
	r := Rect{x, y, w, term_h}
	visible := help_rect_intersects(r, vp)
	phase := h.reduce ? f32(0.75) : f32(math.mod(h.elapsed / 7.2, 1.0))
	if visible && !h.reduce do anim = true

	term_bg := th.dark ? Color{0.06, 0.06, 0.07, 1} : Color{0.11, 0.11, 0.13, 1}
	draw_rect(dl, r, term_bg, 14.0, th.border, 1.0)

	ink := Color{0.93, 0.93, 0.95, 1}
	dim := Color{0.58, 0.58, 0.64, 1}
	draw_ui_icon(dl, .Terminal_Square, r.x + 18.0, r.y + 20.0, 13.0, dim)
	draw_text_ellipsized(dl, "zsh, ~/code/api", r.x + 34.0, Rect{r.x + 34.0, r.y + 10.0, r.w - 110.0, 20.0}, r.w - 110.0, 13.0, ink, .Regular)
	running := phase < 0.45
	if running {
		draw_working_mark(dl, r.x + r.w - 20.0, r.y + 20.0, h.elapsed, Color{0.85, 0.85, 0.89, 1}, 1.0, false)
	} else {
		draw_status_circle(dl, r.x + r.w - 20.0, r.y + 20.0, true, th.status_active)
	}
	draw_rect(dl, Rect{r.x + 14.0, r.y + 38.0, r.w - 28.0, 1.0}, Color{1, 1, 1, 0.10})

	tx := r.x + 18.0
	tw := r.w - 36.0
	cmd := "go test ./auth/..."
	typed := (h.reduce || phase >= 0.25) ? cmd : help_typed_prefix(cmd, phase * 7.2)
	draw_text_ellipsized(dl, fmt.tprintf("$ %s", typed), tx, Rect{tx, r.y + 50.0, tw, 20.0}, tw, 13.0, ink, .Mono)

	if running {
		draw_text_ellipsized(dl, "running TestTokenRefresh...", tx, Rect{tx, r.y + 76.0, tw, 20.0}, tw, 12.5, dim, .Mono)
	} else {
		draw_text_ellipsized(dl, "ok   api/auth   0.14s (14 tests passed)", tx, Rect{tx, r.y + 76.0, tw, 20.0}, tw, 12.5, th.status_active, .Mono)
		// Subtle restart restore divider
		draw_rect(dl, Rect{tx, r.y + 110.0, tw, 1.0}, Color{1, 1, 1, 0.14})
		draw_text_ellipsized(dl, "Session restored after restart", tx, Rect{tx, r.y + 116.0, tw, 18.0}, tw, 11.5, dim, .Regular)
		draw_text_ellipsized(dl, "$ open /tmp/checkout-screenshot.png", tx, Rect{tx, r.y + 144.0, tw, 20.0}, tw, 12.5, ink, .Mono)
	}

	return y + term_h, anim
}

// ── Go further (native Settings rows) ────────────────────────────────────────

@(private = "file")
help_draw_afterwards :: proc(dl: ^Draw_List, h: ^Help_State, app: ^App_State, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool, k_keys: string) -> f32 {
	_ = app
	cy := help_draw_topic_head(dl, x, y, w, "Go further", "", th)
	rows := [4]struct {
		title: string,
		sub:   string,
		btn:   string,
		out_r: ^Rect,
	}{
		{"Keyboard shortcuts", fmt.tprintf("View or rebind every shortcut (%s)", k_keys), "Open Keyboard", &h.after_keys_r},
		{"What's New", "Release notes for recent versions of Diri", "Open What's New", &h.after_whats_new_r},
		{"Welcome to Diri", "Replay the intro and session import", "Open Welcome", &h.after_welcome_r},
		{"Online documentation", "Full guides and MCP tool reference at diri.sh/docs", "Open Docs", &h.after_docs_r},
	}
	row_h: f32 = 58.0
	for r, i in rows {
		if i > 0 {
			draw_rect(dl, Rect{x, cy, w, 1.0}, th.border)
		}
		bw := help_btn_w(r.btn)
		br := Rect{x + w - bw, cy + (row_h - 32.0) * 0.5, bw, 32.0}
		r.out_r^ = br
		draw_ff_button(dl, br, r.btn, .Outline, th, .Compact, live && rect_contains(br, mx, my), false, false)
		tw := max(80.0, br.x - x - 16.0)
		draw_text_ellipsized(dl, r.title, x, Rect{x, cy + 9.0, tw, 20.0}, tw, 13.5, th.text, .Regular)
		draw_text_ellipsized(dl, r.sub, x, Rect{x, cy + 30.0, tw, 18.0}, tw, 12.0, th.text_muted, .Regular)
		cy += row_h
	}
	return cy
}

// ── Scroll offset, click & keyboard handling ─────────────────────────────────

// Lands a topic's title glyphs flush below the 48pt top scroll-fade mask.
help_jump_offset :: proc(h: ^Help_State, sa: ^Scroll_Area, id: Help_Topic_Id) -> f32 {
	target := max(f32(0), h.topic_y[id] - (SCROLL_FADE_SIZE - 12.0))
	max_off := max(f32(0), sa.content_h - h.vp.h)
	return clamp(target, 0, max_off)
}

help_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	h := &g_help
	if !rect_contains(h.vp, x, y) do return false
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}

	// Jump strip links
	for id in Help_Topic_Id {
		if hit(h.jump_r[id], x, y) {
			app.settings_scroll.offset = help_jump_offset(h, &app.settings_scroll, id)
			return true
		}
	}

	// 1. Composer controls
	if hit(h.comp_target_r, x, y) {
		h.comp_target = (h.comp_target + 1) % 3
		return true
	}
	if hit(h.comp_model_r, x, y) {
		h.comp_agent = (h.comp_agent + 1) % 3
		return true
	}
	for i in 0 ..< 4 {
		if hit(h.comp_effort_r[i], x, y) {
			h.comp_effort = i
			return true
		}
	}
	if hit(h.comp_perm_r, x, y) {
		h.comp_perm = (h.comp_perm + 1) % 4
		return true
	}
	if hit(h.comp_followup_r, x, y) {
		h.comp_queue = !h.comp_queue
		return true
	}
	if hit(h.comp_mic_r, x, y) {
		h.comp_dictating = !h.comp_dictating
		return true
	}

	// 2. Real Approval card options / reset
	if h.ask_choice == 0 {
		for i in 0 ..< h.ask_hit.opt_n {
			if hit(h.ask_hit.opt_r[i], x, y) {
				h.ask_choice = i + 1
				return true
			}
		}
	} else if hit(h.ask_reset_r, x, y) {
		h.ask_choice = 0
		ff_ask_anim_reset(&h.ask_anim)
		return true
	}

	// 3. Agents strip & parent fold
	for i in 0 ..< 6 {
		if hit(h.agent_chip_r[i], x, y) {
			h.agent_pick = i
			return true
		}
	}
	if hit(h.agent_fold_r, x, y) {
		h.agent_tree_open = !h.agent_tree_open
		return true
	}

	// 4. Splits & sidebar row segmented controls
	if idx, ok := help_segmented_hit(h.split_tabs_r, 4, x, y); ok {
		h.split_mode = idx
		return true
	}
	if idx, ok := help_segmented_hit(h.row_tabs_r, 5, x, y); ok {
		h.row_state = idx
		return true
	}

	// 5. Canvas toggle & tile click
	if hit(h.canvas_toggle_r, x, y) {
		h.canvas_out = !h.canvas_out
		return true
	}
	for i in 0 ..< 4 {
		if h.canvas_out && hit(h.canvas_tile_r[i], x, y) {
			h.canvas_focus = i
			h.canvas_out = false
			return true
		}
	}

	// 6. Launch Ring slice click
	if hit(h.ring_disc_r, x, y) {
		dx, dy := x - h.ring_center[0], y - h.ring_center[1]
		dist := math.sqrt(dx * dx + dy * dy)
		if dist >= h.ring_radius * 0.25 && dist <= h.ring_radius + 10.0 {
			turn := ring_turn_of(dx, dy)
			idx := int(math.floor(turn * 6.0 + 0.5)) % 6
			h.ring_locked = h.ring_locked == idx ? -1 : idx
			return true
		}
	}

	// 8. Changes & diff
	if idx, ok := help_segmented_hit(h.diff_tabs_r, 3, x, y); ok {
		h.diff_scope = idx
		return true
	}
	if hit(h.diff_stage_r, x, y) {
		h.diff_staged = !h.diff_staged
		return true
	}
	if hit(h.diff_plus_r, x, y) {
		h.diff_comment = !h.diff_comment
		if !h.diff_comment do h.diff_in_prompt = false
		return true
	}
	if hit(h.diff_add_r, x, y) {
		h.diff_in_prompt = !h.diff_in_prompt
		return true
	}

	// 9. Notes
	for i in 0 ..< 3 {
		if hit(h.note_check_r[i], x, y) {
			h.note_checks[i] = !h.note_checks[i]
			return true
		}
	}
	if hit(h.note_slash_r, x, y) {
		h.note_slash_open = !h.note_slash_open
		return true
	}

	// 10. Browser & page markup
	for i in 0 ..< 4 {
		if hit(h.markup_btn_r[i], x, y) {
			h.markup_tool = i
			if i == 3 do h.markup_sent = false
			return true
		}
	}
	if hit(h.markup_add_r, x, y) {
		h.markup_sent = !h.markup_sent
		return true
	}

	// 12. Schedules & events
	if idx, ok := help_segmented_hit(h.event_tabs_r, 4, x, y); ok {
		h.event_src = idx
		h.event_reply = 0
		return true
	}
	for i in 0 ..< 3 {
		if hit(h.event_reply_r[i], x, y) {
			h.event_reply = i == 2 ? 0 : (i + 1)
			return true
		}
	}

	// 13. MCP compact mode
	if hit(h.mcp_switch_r, x, y) {
		h.mcp_compact = !h.mcp_compact
		return true
	}

	// 14. Remote, Cloud & Sandboxes
	if idx, ok := help_segmented_hit(h.env_tabs_r, 4, x, y); ok {
		h.env_pick = idx
		return true
	}
	if hit(h.sandbox_net_r, x, y) {
		h.sandbox_offline = !h.sandbox_offline
		return true
	}

	// 15. Privacy & secrets
	if hit(h.privacy_switch_r, x, y) || hit(h.privacy_pill_r, x, y) {
		h.privacy_on = !h.privacy_on
		return true
	}
	if hit(h.secret_chip_r, x, y) {
		h.secret_revealed = !h.secret_revealed
		return true
	}

	// Go further quick actions
	if hit(h.after_keys_r, x, y) {
		app.settings_tab = .Keyboard
		app.settings_scroll.offset = 0
		return true
	}
	if hit(h.after_whats_new_r, x, y) {
		whats_new_open(app, keep_overlays = true)
		return true
	}
	if hit(h.after_welcome_r, x, y) {
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		welcome_open(app, true)
		return true
	}
	if hit(h.after_docs_r, x, y) {
		diri_os_open_url("https://diri.sh/docs")
		return true
	}
	return false
}

help_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind != .Key_Down do return false
	h := &g_help
	sa := &app.settings_scroll
	max_off := max(f32(0), sa.content_h - h.vp.h)
	#partial switch ev.key {
	case .Down:
		sa.offset = min(max_off, sa.offset + 56.0)
		return true
	case .Up:
		sa.offset = max(0, sa.offset - 56.0)
		return true
	case .Page_Down:
		sa.offset = min(max_off, sa.offset + max(120.0, h.vp.h * 0.8))
		return true
	case .Page_Up:
		sa.offset = max(0, sa.offset - max(120.0, h.vp.h * 0.8))
		return true
	case .Home:
		sa.offset = 0
		return true
	case .End:
		sa.offset = max_off
		return true
	}
	return false
}

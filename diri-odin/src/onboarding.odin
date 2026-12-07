package diri

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// FLUID FUNCTIONALISM STEPPED ONBOARDING & HISTORY IMPORTER
// Mirrors T3 Code's zero-friction first-run onboarding in our Fluid Functionalism
// design system with Family Values progressive stepped disclosure:
//   Step 0: Welcome & Detected Local Agents (Claude, Codex, + Add more agents)
//   Step 1: Import Local Projects & Threads (Claude Code / Codex / Pi history)
//   Step 2: Look & Feel (Live frosted theme, sidebar side, language) -> Import & Start!
// ═════════════════════════════════════════════════════════════════════════════

Onboarding_State :: struct {
	active:          bool,
	step:            int, // 0 = Agents, 1 = Projects, 2 = Style
	step_slide:      Spring,
	show_more_agents: bool,
	proj_scroll:     Scroll_Area,
	proj_hover:      Fluid_Hover,
	step_tab_thumb:  Spring,
	step_tab_hover:  Fluid_Hover,
	disc:            Discovery_Result,
}

Onboarding_Hit :: struct {
	step_pills:     [3]Rect,
	more_agents_r:  Rect,
	select_all_r:   Rect,
	select_none_r:  Rect,
	proj_list_vp:   Rect,
	proj_rows:      [MAX_DISCOVERED_PROJECTS]Rect,
	mode_pills:     [2]Rect, // Dark / Light
	theme_pills:    [6]Rect, // Neutral .. Gruvbox
	side_pills:     [2]Rect, // Left / Right
	lang_pills:     [3]Rect, // EN / ES / 中文
	back_or_skip_r: Rect,
	primary_cta_r:  Rect,
}

// Crisp minimal Fluid Functionalism checkbox (5pt rounded square + vector SDF checkmark, never "..."!)
draw_ff_checkbox :: proc(dl: ^Draw_List, r: Rect, checked: bool, th: ^Theme) {
	if checked {
		draw_rect(dl, r, th.primary_bg, 5.0)
		draw_check_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, th.primary_fg)
	} else {
		draw_rect(dl, r, Color{0, 0, 0, 0}, 5.0, th.border_strong, 1.2)
	}
}

onboarding_goto_step :: proc(ob: ^Onboarding_State, target: int) {
	t := clamp(target, 0, 2)
	if t == ob.step do return
	dir: f32 = (t > ob.step) ? 1.0 : -1.0
	ob.step = t
	ob.step_tab_thumb.target = f32(t)
	ob.step_slide.value = dir * 24.0
	ob.step_slide.target = 0.0
	ob.step_slide.vel = 0
}

format_import_cta :: proc(buf: []u8, loc: Locale, selected: int) -> string {
	if selected <= 0 do return tr(loc, .Ob_Start_Diri)
	switch loc {
	case .EN:
		return selected == 1 ? fmt.bprintf(buf, "Import 1 project and start") : fmt.bprintf(buf, "Import %d projects and start", selected)
	case .ES:
		return selected == 1 ? fmt.bprintf(buf, "Importar 1 proyecto y empezar") : fmt.bprintf(buf, "Importar %d proyectos y empezar", selected)
	case .ZH:
		return fmt.bprintf(buf, "导入 %d 个项目并开始", selected)
	}
	return tr(loc, .Ob_Start_Diri)
}

format_selected_summary :: proc(buf: []u8, loc: Locale, sel, total: int) -> string {
	switch loc {
	case .EN: return fmt.bprintf(buf, "%d of %d selected", sel, total)
	case .ES: return fmt.bprintf(buf, "%d de %d seleccionados", sel, total)
	case .ZH: return fmt.bprintf(buf, "已选 %d / %d 个", sel, total)
	}
	return fmt.bprintf(buf, "%d of %d selected", sel, total)
}

// Compute exact layout for the centered frosted-glass Stepped Onboarding screen
compute_onboarding_hit :: proc(ob: ^Onboarding_State, width, height: f32) -> (col_r: Rect, card_r: Rect, hit: Onboarding_Hit) {
	col_w := min(max(360.0, width - 80.0), 640.0)
	col_x := (width - col_w) * 0.5
	top_y := max(54.0, (height - 560.0) * 0.36)
	col_r = Rect{col_x, top_y, col_w, min(560.0, height - top_y - 24.0)}

	// Top 3-step segmented pill track
	step_w := min(col_w, 336.0)
	step_x := col_x
	step_r := Rect{step_x, top_y, step_w, 32.0}
	sw := (step_r.w - 6.0) / 3.0
	for i in 0 ..< 3 {
		hit.step_pills[i] = Rect{step_r.x + 3 + f32(i) * sw, step_r.y + 3, sw, step_r.h - 6}
	}

	// Main card below header (compact content-fitted height on Step 0, generous scroll card on Step 1!)
	card_y := top_y + 104.0
	footer_h: f32 = 54.0
	max_card_h := max(220.0, min(392.0, height - card_y - footer_h - 24.0))
	card_h := max_card_h
	if ob.step == 0 {
		want_h: f32 = ob.show_more_agents ? (14.0 + 44.0 * 2 + 44.0 + 36.0 * 5 + 14.0) : (14.0 + 44.0 * 2 + 44.0 + 10.0)
		card_h = min(max_card_h, want_h)
	} else if ob.step == 2 {
		card_h = min(max_card_h, 326.0)
	}
	card_r = Rect{col_x, card_y, col_w, card_h}

	// Footer CTA buttons
	fy := card_r.y + card_r.h + 18.0
	hit.back_or_skip_r = Rect{col_x, fy, 88.0, 36.0}
	cta_w: f32 = (ob.step == 2) ? 236.0 : 124.0
	hit.primary_cta_r = Rect{col_x + col_w - cta_w, fy, cta_w, 36.0}

	switch ob.step {
	case 0:
		// Step 0: Agents card
		hit.more_agents_r = Rect{card_r.x + 12, card_r.y + 14 + 44 * 2 + 4, card_r.w - 24, 38}
	case 1:
		// Step 1: Projects history importer
		hit.select_none_r = Rect{card_r.x + card_r.w - 14 - 82, card_r.y + 10, 82, 26}
		hit.select_all_r = Rect{hit.select_none_r.x - 6 - 76, card_r.y + 10, 76, 26}
		hit.proj_list_vp = Rect{card_r.x, card_r.y + 44, card_r.w, max(60, card_r.h - 48)}
		py := hit.proj_list_vp.y + 4 - ob.proj_scroll.offset
		for i in 0 ..< ob.disc.project_count {
			hit.proj_rows[i] = Rect{card_r.x + 8, py + f32(i) * 38.0, card_r.w - 20, 36.0}
		}
		ob.proj_scroll.content_h = f32(ob.disc.project_count) * 38.0 + 12.0
	case 2:
		// Step 2: Live Style & Preferences card
		px := card_r.x + 18
		pw := card_r.w - 36
		// Row 0: Appearance (Dark / Light)
		for i in 0 ..< 2 {
			hit.mode_pills[i] = Rect{px + pw - 168 + f32(i) * 86, card_r.y + 22, 82, 32}
		}
		// Row 1: Color Themes (6 pill chips across 2 rows of 3)
		tw := (pw - 16) / 3.0
		for i in 0 ..< 6 {
			hit.theme_pills[i] = Rect{px + f32(i % 3) * (tw + 8), card_r.y + 106 + f32(i / 3) * 38, tw, 32}
		}
		// Row 2: Sidebar Side (Left / Right)
		for i in 0 ..< 2 {
			hit.side_pills[i] = Rect{px + pw - 168 + f32(i) * 86, card_r.y + 206, 82, 32}
		}
		// Row 3: Language (EN / ES / 中文)
		for i in 0 ..< 3 {
			hit.lang_pills[i] = Rect{px + pw - 210 + f32(i) * 72, card_r.y + 272, 66, 32}
		}
	}
	return col_r, card_r, hit
}

// Import selected projects + their real local threads straight into the Diri sidebar!
import_selected_projects_into_app :: proc(app: ^App_State) {
	ob := &app.onboarding
	sel_count := discovery_selected_count(&ob.disc)
	if sel_count <= 0 {
		// Keep clean fresh workspace on Home!
		ob.active = false
		app.onboarding_completed = true
		start_new_chat_home(app)
		persist_prefs_to_daemon(app)
		return
	}

	// Add each selected project as a sidebar group, keeping existing groups and threads intact
	// (dedupe by path). Past CLI sessions are not imported as threads: Diri can't show their
	// messages, so they'd only appear as empty rows titled with raw prompt text.
	for pi in 0 ..< ob.disc.project_count {
		p := &ob.disc.projects[pi]
		if !p.selected do continue
		if app.group_count >= MAX_GROUPS do break

		ppath := strings.trim_right(project_path(p), "/")
		exists := false
		for gi in 0 ..< app.group_count {
			eg := &app.groups[gi]
			if eg.path_len > 0 && strings.trim_right(string(eg.path_buf[:eg.path_len]), "/") == ppath {
				exists = true
				break
			}
		}
		if exists do continue

		g := &app.groups[app.group_count]
		app.group_count += 1
		g^ = Sidebar_Group{}
		pn := min(p.name_len, len(g.name_buf))
		copy(g.name_buf[:pn], p.name_buf[:pn])
		g.name_len = pn
		ppn := min(p.path_len, len(g.path_buf))
		copy(g.path_buf[:ppn], p.path_buf[:ppn])
		g.path_len = ppn
	}

	ob.active = false
	app.onboarding_completed = true
	app.sidebar_scroll.offset = 0
	start_new_chat_home(app, 0)
	persist_onboarding_to_daemon(app)
}

// Handle all pointer, scroll & keyboard events while Onboarding is active
onboarding_handle_events :: proc(app: ^App_State, events: [^]Event, event_count: i32, width, height: f32) {
	ob := &app.onboarding
	_, _, hit := compute_onboarding_hit(ob, width, height)

	for ei in 0 ..< event_count {
		ev := events[ei]
		#partial switch ev.kind {
		case .Mouse_Move:
			app.mouse_x = ev.x
			app.mouse_y = ev.y
			if ob.step == 1 {
				scroll_area_pointer_move(&ob.proj_scroll, hit.proj_list_vp, ev.y)
			}
		case .Mouse_Up:
			app.mouse_down = false
			scroll_area_pointer_up(&ob.proj_scroll)
		case .Scroll:
			if ob.step == 1 && rect_contains(hit.proj_list_vp, ev.x, ev.y) {
				scroll_area_wheel(&ob.proj_scroll, ev.dy, hit.proj_list_vp.h)
			}
		case .Key_Down:
			if ev.key == .Enter {
				if ob.step < 2 {
					onboarding_goto_step(ob, ob.step + 1)
				} else {
					import_selected_projects_into_app(app)
				}
			} else if ev.key == .Escape {
				if ob.step > 0 {
					onboarding_goto_step(ob, ob.step - 1)
				} else {
					ob.active = false
					app.onboarding_completed = true
					persist_prefs_to_daemon(app)
				}
			}
		case .Mouse_Down:
			app.mouse_x = ev.x
			app.mouse_y = ev.y
			app.mouse_down = true

			// Native macOS titlebar drag / double-click zoom on empty top 44pt strip!
			if ev.y <= 44.0 {
				diri_os_begin_titlebar_drag()
				continue
			}

			// Step pills navigation
			for i in 0 ..< 3 {
				if rect_contains(hit.step_pills[i], ev.x, ev.y) {
					onboarding_goto_step(ob, i)
					break
				}
			}

			// Footer Back/Skip & Primary CTA
			if rect_contains(hit.back_or_skip_r, ev.x, ev.y) {
				if ob.step == 0 {
					ob.active = false
					app.onboarding_completed = true
					persist_prefs_to_daemon(app)
				} else {
					onboarding_goto_step(ob, ob.step - 1)
				}
				continue
			}
			if rect_contains(hit.primary_cta_r, ev.x, ev.y) {
				if ob.step < 2 {
					onboarding_goto_step(ob, ob.step + 1)
				} else {
					import_selected_projects_into_app(app)
				}
				continue
			}

			switch ob.step {
			case 0:
				if rect_contains(hit.more_agents_r, ev.x, ev.y) {
					ob.show_more_agents = !ob.show_more_agents
				}
			case 1:
				if scroll_area_pointer_down(&ob.proj_scroll, hit.proj_list_vp, ev.x, ev.y) {
					continue
				}
				if rect_contains(hit.select_all_r, ev.x, ev.y) {
					discovery_select_all(&ob.disc, true)
				} else if rect_contains(hit.select_none_r, ev.x, ev.y) {
					discovery_select_all(&ob.disc, false)
				} else if rect_contains(hit.proj_list_vp, ev.x, ev.y) {
					for i in 0 ..< ob.disc.project_count {
						if rect_contains(hit.proj_rows[i], ev.x, ev.y) {
							ob.disc.projects[i].selected = !ob.disc.projects[i].selected
							break
						}
					}
				}
			case 2:
				for i in 0 ..< 2 {
					if rect_contains(hit.mode_pills[i], ev.x, ev.y) {
						app.dark_mode = (i == 0)
					}
					if rect_contains(hit.side_pills[i], ev.x, ev.y) {
						want := (i == 1) ? Sidebar_Side.Right : Sidebar_Side.Left
						if want != app.sidebar_side do toggle_sidebar_side(app)
					}
				}
				for i in 0 ..< 6 {
					if rect_contains(hit.theme_pills[i], ev.x, ev.y) {
						app.theme_preset = Theme_Preset(i)
					}
				}
				for i in 0 ..< 3 {
					if rect_contains(hit.lang_pills[i], ev.x, ev.y) {
						app.locale = Locale(i)
					}
				}
			}
		}
	}
}

// Render the stepped Fluid Functionalism Onboarding view
draw_onboarding_screen :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	th: ^Theme,
	width, height, dt: f32,
) -> bool {
	ob := &app.onboarding
	mx, my := app.mouse_x, app.mouse_y
	anim := false
	anim |= spring_step(&ob.step_slide, dt, 0.20)
	anim |= spring_step(&ob.step_tab_thumb, dt, 0.16)

	col_r, card_r, hit := compute_onboarding_hit(ob, width, height)

	// Fluid Hover for step tabs
	st_r: Rect
	st_on := false
	for i in 0 ..< 3 {
		if rect_contains(hit.step_pills[i], mx, my) {
			st_r = hit.step_pills[i]
			st_on = true
			break
		}
	}
	fluid_hover_target(&ob.step_tab_hover, st_r, st_on)
	anim |= fluid_hover_step(&ob.step_tab_hover, dt)

	// Fluid Hover for projects list
	pr_r: Rect
	pr_on := false
	if ob.step == 1 && rect_contains(hit.proj_list_vp, mx, my) {
		for i in 0 ..< ob.disc.project_count {
			if rect_contains(hit.proj_rows[i], mx, my) {
				pr_r = hit.proj_rows[i]
				pr_on = true
				break
			}
		}
	}
	fluid_hover_target(&ob.proj_hover, pr_r, pr_on)
	anim |= fluid_hover_step(&ob.proj_hover, dt)

	// Cursor feedback
	cursor := Cursor_Kind.Arrow
	if st_on || pr_on || rect_contains(hit.back_or_skip_r, mx, my) || rect_contains(hit.primary_cta_r, mx, my) {
		cursor = .Pointer
	} else if ob.step == 0 && rect_contains(hit.more_agents_r, mx, my) {
		cursor = .Pointer
	} else if ob.step == 1 && (rect_contains(hit.select_all_r, mx, my) || rect_contains(hit.select_none_r, mx, my)) {
		cursor = .Pointer
	} else if ob.step == 2 {
		for r in hit.mode_pills { if rect_contains(r, mx, my) do cursor = .Pointer }
		for r in hit.theme_pills { if rect_contains(r, mx, my) do cursor = .Pointer }
		for r in hit.side_pills { if rect_contains(r, mx, my) do cursor = .Pointer }
		for r in hit.lang_pills { if rect_contains(r, mx, my) do cursor = .Pointer }
	}
	diri_os_set_cursor(i32(cursor))

	// 1. Top 3-Step Pill Track
	step_w := min(col_r.w, 336.0)
	step_track := Rect{col_r.x, col_r.y, step_w, 32.0}
	step_opts := [3]string{tr(app.locale, .Ob_Step_Agents), tr(app.locale, .Ob_Step_Projects), tr(app.locale, .Ob_Step_Style)}
	draw_ff_tabs(dl, step_track, step_opts[:], ob.step, ob.step_tab_thumb.value, &ob.step_tab_hover, th, .Compact)

	// 2. Step Title + Subtitle (slides gently on step transitions!)
	sx := col_r.x + ob.step_slide.value
	title_txt, sub_txt: string
	sub_buf: [160]u8
	switch ob.step {
	case 0:
		title_txt = tr(app.locale, .Ob_Welcome)
		sub_txt = fmt.bprintf(sub_buf[:], "%s %s.", tr(app.locale, .Ob_Setting_Up), device_name_str(&ob.disc))
	case 1:
		title_txt = tr(app.locale, .Ob_Import_Title)
		sub_txt = tr(app.locale, .Ob_Import_Sub)
	case 2:
		title_txt = tr(app.locale, .Ob_Style_Title)
		sub_txt = tr(app.locale, .Ob_Style_Sub)
	}
	draw_text_ellipsized(dl, title_txt, sx, Rect{sx, col_r.y + 44, col_r.w, 30}, col_r.w, 23.0, th.text, .Medium)
	draw_text_ellipsized(dl, sub_txt, sx, Rect{sx, col_r.y + 76, col_r.w, 20}, col_r.w, 13.0, th.text_muted, .Regular)

	// 3. Elevated Frosted Step Card
	slide_card := Rect{card_r.x + ob.step_slide.value, card_r.y, card_r.w, card_r.h}
	draw_surface(dl, slide_card, 1, 16.0, th, 1)
	{
		old := clip_push(dl, slide_card)
		defer dl.clip = old

		switch ob.step {
		case 0:
			// Detected Agents list with real CoreGraphics brand logos + real session counts!
			ay := slide_card.y + 12.0
			for i in 0 ..< 2 {
				ag := ob.disc.agents[i]
				rr := Rect{slide_card.x + 16, ay, slide_card.w - 32, 44}
				draw_agent_logo(dl, ag.logo_id, rr.x + 12, rr.y + 22, 17.0, agent_brand_color(ag.logo_id, th))
				draw_text_centered_y(dl, ag.name, rr.x + 34, rr, 14.0, th.text, .Regular)

				if ag.ready {
					st_lbl := fmt.tprintf("✓  %s", tr(app.locale, .Ob_Ready))
					st_w := measure_text(st_lbl, 12.5, .Regular)
					draw_text_right(dl, st_lbl, rr, 6, 12.5, th.status_active, .Regular)
					if ag.session_count > 0 {
						sc_buf: [32]u8
						sc_lbl := fmt.bprintf(sc_buf[:], "%d sessions", ag.session_count)
						draw_text_right(dl, sc_lbl, rr, st_w + 22, 12.0, th.text_muted, .Mono)
					}
				} else {
					draw_text_right(dl, tr(app.locale, .Ob_Not_Installed), rr, 6, 12.5, th.text_muted, .Regular)
				}
				draw_rect(dl, Rect{rr.x, rr.y + 44, rr.w, 1}, th.border)
				ay += 44.0
			}

			// Expandable "+ Add more agents" row showing real vector brand logos inline!
			mr := Rect{hit.more_agents_r.x + ob.step_slide.value, hit.more_agents_r.y, hit.more_agents_r.w, hit.more_agents_r.h}
			m_hov := rect_contains(hit.more_agents_r, mx, my)
			if m_hov do draw_rect(dl, mr, th.hover_fill, 12.0)
			draw_plus_icon(dl, mr.x + 16, mr.y + 19, th.text_muted, 4.5)
			add_lbl := tr(app.locale, .Ob_Add_More_Agents)
			draw_text_centered_y(dl, add_lbl, mr.x + 36, mr, 13.0, th.text_secondary, .Regular)
			if !ob.show_more_agents {
				lx := mr.x + 36 + measure_text(add_lbl, 13.0, .Regular) + 18
				for i in 2 ..< ob.disc.agent_count {
					ag := ob.disc.agents[i]
					if lx > mr.x + mr.w - 38 do break
					draw_agent_logo(dl, ag.logo_id, lx, mr.y + 19, 15.0, ag.ready ? agent_brand_color(ag.logo_id, th) : th.text_muted)
					lx += 24
				}
			}
			draw_chevron_down(dl, mr.x + mr.w - 16, mr.y + 19, th.text_muted, ob.show_more_agents)

			if ob.show_more_agents {
				sy := mr.y + 42.0
				for i in 2 ..< ob.disc.agent_count {
					ag := ob.disc.agents[i]
					sr := Rect{slide_card.x + 24, sy, slide_card.w - 40, 36}
					draw_agent_logo(dl, ag.logo_id, sr.x + 12, sr.y + 18, 15.0, ag.ready ? agent_brand_color(ag.logo_id, th) : th.text_muted)
					draw_text_centered_y(dl, ag.name, sr.x + 32, sr, 13.0, ag.ready ? th.text : th.text_secondary, .Regular)
					if ag.ready {
						st_lbl := fmt.tprintf("✓  %s", tr(app.locale, .Ob_Ready))
						st_w := measure_text(st_lbl, 12.0, .Regular)
						draw_text_right(dl, st_lbl, sr, 6, 12.0, th.status_active, .Regular)
						if ag.session_count > 0 {
							sc_buf: [32]u8
							sc_lbl := fmt.bprintf(sc_buf[:], "%d", ag.session_count)
							draw_text_right(dl, sc_lbl, sr, st_w + 20, 11.5, th.text_muted, .Mono)
						}
					} else {
						draw_text_right(dl, tr(app.locale, .Ob_Not_Installed), sr, 6, 12.0, th.text_muted, .Regular)
					}
					sy += 36.0
				}
			}

		case 1:
			// Step 1: Projects & Threads Importer (exact T3 Code utility in Fluid Functionalism!)
			sel_n := discovery_selected_count(&ob.disc)
			sum_buf: [64]u8
			sum_txt := format_selected_summary(sum_buf[:], app.locale, sel_n, ob.disc.project_count)
			draw_text_centered_y(dl, sum_txt, slide_card.x + 16, Rect{slide_card.x + 16, slide_card.y + 6, 220, 34}, 12.5, th.text_muted, .Regular)

			sa_r := Rect{hit.select_all_r.x + ob.step_slide.value, hit.select_all_r.y, hit.select_all_r.w, hit.select_all_r.h}
			sn_r := Rect{hit.select_none_r.x + ob.step_slide.value, hit.select_none_r.y, hit.select_none_r.w, hit.select_none_r.h}
			draw_ff_button(dl, sa_r, tr(app.locale, .Ob_Select_All), .Ghost, th, .Compact, rect_contains(hit.select_all_r, mx, my), false, false)
			draw_ff_button(dl, sn_r, tr(app.locale, .Ob_Select_None), .Ghost, th, .Compact, rect_contains(hit.select_none_r, mx, my), false, false)
			draw_rect(dl, Rect{slide_card.x, slide_card.y + 43, slide_card.w, 1}, th.border)

			vp := Rect{hit.proj_list_vp.x + ob.step_slide.value, hit.proj_list_vp.y, hit.proj_list_vp.w, hit.proj_list_vp.h}
			vp_old := clip_push(dl, vp)
			if ob.disc.project_count == 0 {
				draw_text_wrapped(dl, tr(app.locale, .Ob_No_History), vp.x + 20, vp.y + 24, vp.w - 40, 13.5, 20.0, th.text_muted, .Regular)
			} else {
				draw_fluid_hover(dl, &ob.proj_hover, th.hover_fill, 10.0)
				now_unix := time.time_to_unix(time.now())
				for i in 0 ..< ob.disc.project_count {
					p := &ob.disc.projects[i]
					rr := Rect{hit.proj_rows[i].x + ob.step_slide.value, hit.proj_rows[i].y, hit.proj_rows[i].w, hit.proj_rows[i].h}
					if rr.y + rr.h < vp.y || rr.y > vp.y + vp.h do continue

					cb_r := Rect{rr.x + 10, rr.y + 10, 16, 16}
					draw_ff_checkbox(dl, cb_r, p.selected, th)

					// Right columns: relative age + thread count + agent icons (Claude / Codex / Pi)
					age_buf: [16]u8
					age_s := format_relative_age(age_buf[:], now_unix, p.last_active)
					cnt_buf: [16]u8
					cnt_s := fmt.bprintf(cnt_buf[:], "%d", p.thread_count)

					draw_text_right(dl, age_s, rr, 10, 11.5, th.text_muted, .Regular)
					draw_text_right(dl, cnt_s, rr, 52, 11.5, th.text_muted, .Mono)

					icon_x := rr.x + rr.w - 102
					if p.has_pi {
						draw_agent_logo(dl, 2, icon_x, rr.y + 18, 13.0, agent_brand_color(2, th))
						icon_x -= 18
					}
					if p.has_codex {
						draw_agent_logo(dl, 1, icon_x, rr.y + 18, 14.0, th.text_secondary)
						icon_x -= 19
					}
					if p.has_claude {
						draw_agent_logo(dl, 0, icon_x, rr.y + 18, 14.0, agent_brand_color(0, th))
						icon_x -= 19
					}

					// Name + quiet path
					name := project_name(p)
					path := project_path(p)
					nx := cb_r.x + 26
					max_meta_x := icon_x - 8
					nw := min(measure_text(name, 13.0, .Regular), max(60.0, (max_meta_x - nx) * 0.55))
					draw_text_ellipsized(dl, name, nx, rr, nw + 2, 13.0, p.selected ? th.text : th.text_secondary, .Regular)
					path_x := nx + nw + 10
					if max_meta_x - path_x > 48 {
						draw_text_ellipsized(dl, path, path_x, rr, max_meta_x - path_x, 11.5, th.text_muted, .Regular)
					}
				}
				anim |= draw_overlay_scrollbar(dl, vp, &ob.proj_scroll, mx, my, th, dt)
			}
			dl.clip = vp_old

		case 2:
			// Step 2: Live Theme, Sidebar Side & Language Personalization!
			px := slide_card.x + 18
			pw := slide_card.w - 36

			// Row 0: Appearance (Dark / Light)
			draw_text_centered_y(dl, tr(app.locale, .Appearance), px, Rect{px, slide_card.y + 22, 160, 32}, 13.5, th.text, .Regular)
			m_lbls := [2]string{tr(app.locale, .Theme_Dark), tr(app.locale, .Theme_Light)}
			for i in 0 ..< 2 {
				r := Rect{hit.mode_pills[i].x + ob.step_slide.value, hit.mode_pills[i].y, hit.mode_pills[i].w, hit.mode_pills[i].h}
				sel := (i == 0 && app.dark_mode) || (i == 1 && !app.dark_mode)
				draw_ff_button(dl, r, m_lbls[i], sel ? .Primary : .Outline, th, .Compact, rect_contains(hit.mode_pills[i], mx, my), false, false)
			}
			draw_rect(dl, Rect{px, slide_card.y + 70, pw, 1}, th.border)

			// Row 1: Color Theme (6 popular themes!)
			draw_text_centered_y(dl, tr(app.locale, .Theme_Palette), px, Rect{px, slide_card.y + 78, 220, 22}, 13.5, th.text, .Regular)
			p_keys := [6]Str_Id{.Preset_Neutral, .Preset_Rose_Pine, .Preset_Catppuccin, .Preset_Tokyo_Night, .Preset_Nord, .Preset_Gruvbox}
			for i in 0 ..< 6 {
				r := Rect{hit.theme_pills[i].x + ob.step_slide.value, hit.theme_pills[i].y, hit.theme_pills[i].w, hit.theme_pills[i].h}
				sel := (int(app.theme_preset) == i)
				draw_ff_button(dl, r, tr(app.locale, p_keys[i]), sel ? .Primary : .Outline, th, .Compact, rect_contains(hit.theme_pills[i], mx, my), false, false)
			}
			draw_rect(dl, Rect{px, slide_card.y + 190, pw, 1}, th.border)

			// Row 2: Sidebar Side (Left / Right)
			draw_text_centered_y(dl, tr(app.locale, .Sidebar_Side), px, Rect{px, slide_card.y + 206, 160, 32}, 13.5, th.text, .Regular)
			s_lbls := [2]string{tr(app.locale, .Side_Left), tr(app.locale, .Side_Right)}
			for i in 0 ..< 2 {
				r := Rect{hit.side_pills[i].x + ob.step_slide.value, hit.side_pills[i].y, hit.side_pills[i].w, hit.side_pills[i].h}
				sel := (i == 0 && app.sidebar_side == .Left) || (i == 1 && app.sidebar_side == .Right)
				draw_ff_button(dl, r, s_lbls[i], sel ? .Primary : .Outline, th, .Compact, rect_contains(hit.side_pills[i], mx, my), false, false)
			}
			draw_rect(dl, Rect{px, slide_card.y + 254, pw, 1}, th.border)

			// Row 3: Language (EN / ES / 中文)
			draw_text_centered_y(dl, tr(app.locale, .Language), px, Rect{px, slide_card.y + 272, 160, 32}, 13.5, th.text, .Regular)
			l_lbls := [3]string{"EN", "ES", "中文"}
			for i in 0 ..< 3 {
				r := Rect{hit.lang_pills[i].x + ob.step_slide.value, hit.lang_pills[i].y, hit.lang_pills[i].w, hit.lang_pills[i].h}
				sel := (int(app.locale) == i)
				draw_ff_button(dl, r, l_lbls[i], sel ? .Primary : .Outline, th, .Compact, rect_contains(hit.lang_pills[i], mx, my), false, false)
			}
		}
	}

	// 4. Footer Back/Skip & Primary CTA (Full-pill Fluid Functionalism buttons!)
	left_lbl := (ob.step == 0) ? tr(app.locale, .Q_Skip) : tr(app.locale, .Q_Back)
	draw_ff_button(dl, hit.back_or_skip_r, left_lbl, ob.step == 0 ? .Ghost : .Outline, th, .Default, rect_contains(hit.back_or_skip_r, mx, my), false, false)

	cta_buf: [64]u8
	cta_lbl := (ob.step < 2) ? tr(app.locale, .Ob_Continue) : format_import_cta(cta_buf[:], app.locale, discovery_selected_count(&ob.disc))
	draw_ff_button(dl, hit.primary_cta_r, cta_lbl, .Primary, th, .Default, rect_contains(hit.primary_cta_r, mx, my), false, false)

	return anim
}

@(test)
test_onboarding_waits_for_saved_prefs_and_imports_projects_only :: proc(t: ^testing.T) {
	app_init()
	defer store_state_destroy(&g_app.client.state)
	testing.expect_value(t, g_app.agent_count, 0)
	testing.expect_value(t, g_app.group_count, 0)
	testing.expect(t, !g_app.onboarding.active, "no onboarding before saved prefs are known")

	// Returning user: saved prefs say onboarding is done, so it stays closed.
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	g_app.client.state.prefs.onboarding_completed = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, !g_app.onboarding.active, "completed onboarding never reopens on launch")

	// New user: first sync without completed onboarding opens it.
	store_state_destroy(&g_app.client.state)
	app_init()
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	testing.expect(t, g_app.onboarding.active, "first run shows onboarding")

	// Import adds only new projects (dedupe by path) and creates no threads.
	g_app.groups[0] = Sidebar_Group{}
	copy(g_app.groups[0].path_buf[:], "/w/anara")
	g_app.groups[0].path_len = len("/w/anara")
	g_app.group_count = 1
	ob := &g_app.onboarding
	ob.disc.project_count = 2
	for path, i in ([2]string{"/w/anara/", "/w/surface"}) {
		p := &ob.disc.projects[i]
		p^ = Discovered_Project{selected = true, thread_titles = 1}
		copy(p.path_buf[:], path)
		p.path_len = len(path)
		copy(p.threads[0].title_buf[:], "<pasted_content id=\"x\">")
		p.threads[0].title_len = 10
	}
	import_selected_projects_into_app(&g_app)
	testing.expect_value(t, g_app.group_count, 2)
	testing.expect_value(t, string(g_app.groups[1].path_buf[:g_app.groups[1].path_len]), "/w/surface")
	testing.expect_value(t, g_app.agent_count, 0)
	testing.expect(t, g_app.onboarding_completed, "import completes onboarding")
}

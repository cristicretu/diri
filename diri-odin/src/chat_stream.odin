package diri

// One chat's messages, drawn into a column: the single chat on the sheet and every chat in a split go
// through here, so what a reply shows (its steps as pages, its words that can be answered in place, the
// actions under it) is the same wherever the chat is. `Chat_Stream` says where and how much it may do:
// a chat that is not focused draws everything but takes no clicks, keys or selection (its `wi` is nil).
//
// What happens around the messages (scroll, follow, the rail, find) stays with the caller.

Chat_Stream :: struct {
	live:    ^Store_Thread,
	a:       ^Agent_Thread,
	ai:      int, // the row it belongs to
	model:   Model_Spec, // the composer's model for the focused chat (a reply not started yet shows it)
	comp:    Composer_Send,
	col_x:   f32,
	col_w:   f32,
	inset:   f32, // reply content starts this far into the column (chat_column.odin)
	vp:      Rect, // the chat's viewport
	draw_vp: Rect, // what is drawn of it (past the composer's blur)
	sm:      Size_Metrics,
	scroll:  ^Scroll_Area,
	cache:   ^Chat_Height_Cache,
	follow:  ^Chat_Follow, // nil: a pane, which follows its end by `a.saved_follow`
	rail:    ^Message_Scroller_State, // nil: no preview rail (a pane)
	wi:      ^Words_Interact, // nil: not focused
	sel:     ^Words_Selection,
	split:   bool,
	zoom:    u64, // which pane, from 1 (0: the single chat): one chat in two panes keeps its pictures apart
}

// Once a frame, before any chat is drawn: the hit lists the chats fill. A split draws several chats; only
// the focused one records clicks, but everything they draw (work logs, subagents) shares these lists.
chat_stream_frame_begin :: proc(app: ^App_State) {
	msg_actions_begin()
	reply_logos_begin() // msg_header.odin
	user_fold_begin() // user_fold.odin
	subagents_frame_begin() // subagents.odin
	app.steps_hit_count = 0
	app.reply_hit_count = 0
}

// Where the first message starts below the top of the viewport.
chat_stream_top :: proc(split: bool) -> f32 {return split ? 16.0 : 18.0}

// Draws the messages and what follows them (the working line, plan, banners, the queue). Returns where
// the chat ends and the draw list's range holding the queue ([cgo_k0, cgo_k1), composer_go.odin).
chat_draw_stream :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	v: ^Chat_Stream,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> (cy: f32, anim, ambient_anim: bool, cgo_k0, cgo_k1: i32) {
	live := v.live
	focused := v.wi != nil
	media := g_media
	defer g_media = media
	g_media = media_chat(live, v.vp, v.zoom) // media_paths.odin
	turn_pages_pick(live.id) // turn_pages.odin: each chat has its own
	note_mx := blocked ? f32(-1e6) : mx
	blocked := blocked || !focused
	g_words_rest = !focused // words_md.odin
	defer g_words_rest = false
	chat_y0 := scroll_shown(v.scroll)
	find_room_val := chat_find_room(live, v.scroll, v.sel) // chat_find.odin
	base_y := v.vp.y + chat_stream_top(v.split) + find_room_val - chat_y0
	cy = base_y
	if focused {
		words_interact_reset(v.wi, chat_y0, v.vp)
		words_keep_lay(v, base_y + chat_y0) // words_keep.odin
		_ = chat_find_chat_begin(app, live) // chat_find.odin
	}
	last_had_steps := false
	chat_height_cache_bind(v.cache, live.id, len(live.messages))
	grp_live := group_live_idx(live) // main agent's streaming reply; tagged agents have their own blocks (group_chat.odin)
	grp_inline := grp_live >= 0 && grp_live != len(live.messages) - 1
	msg_from := chat_from(live) // chat_open.odin
	n_msgs := len(live.messages)
	chat_vis_rev := visual_state_rev()
	chat_cw_rev := code_wrap_rev()
	chat_td_rev := tool_details_version(live.id)
	chat_img_gen := diri_os_image_gen()
	chat_priv := privacy_mode_active()
	chat_tbl_wide := chat_table_room(v.vp)
	if skin_has_balloons(th) do chat_tbl_wide = {left = v.col_x + v.inset, right = v.col_x + v.col_w} // a table stays inside its balloon
	m_lay := chat_lay(v.cache, v.col_w, v.sm, v.split, v.inset, chat_tbl_wide)
	m_noted := false
	m_reading := v.follow != nil ? !chat_following(v.follow) && !chat_gliding(v.follow) && !v.scroll.dragging : !v.a.saved_follow && !v.scroll.dragging
	can_fast := v.rail != nil && !live.running && !cgo_open() && !v.cache.slide && !g_search.jump_active && !g_find.frame_on
	fast_hit := can_fast && chat_height_cache_fast_ok(v.cache, msg_from, n_msgs, v.col_w, v.inset, v.sm, find_room_val, chat_tbl_wide, app.size_tier, app.locale, chat_priv, app.client.dirty_version, chat_vis_rev, chat_cw_rev, chat_td_rev, chat_img_gen)
	rail_copied := fast_hit
	any_pending_or_carried := false
	loop_start := msg_from
	if fast_hit {
		append(&v.rail.items, ..v.cache.fast.rail_items[:])
		loop_start = chat_height_cache_find_first_vis(v.cache, msg_from, n_msgs, base_y, v.draw_vp.y - CHAT_CULL_MARGIN)
		// Back up to start of a same-author reply run so run_y_start stays exact.
		for loop_start > msg_from && loop_start < n_msgs && !live.messages[loop_start].from_user && reply_head_kind(live.messages[:], loop_start, live.model_id) == .Continue {
			loop_start -= 1
		}
		if m_reading && v.a.anchor.id != 0 && v.a.anchor.offset == v.scroll.offset {
			an_mi := int(v.a.anchor.id) - 1
			if an_mi >= msg_from && an_mi < loop_start {
				ae := v.cache.entries[an_mi]
				anim |= chat_anchor_note(&v.a.anchor, &m_noted, an_mi, base_y + ae.y_off + v.scroll.over - v.vp.y, ae, v.scroll.offset, v.col_w, v.sm, m_reading)
			}
		}
		if loop_start < n_msgs {
			cy = base_y + v.cache.entries[loop_start].y_off
		} else {
			cy = base_y + v.cache.fast.total_h
		}
	}
	run_y_start: f32 = 0
	in_reply_run := false
	for mi := loop_start; mi < n_msgs; mi += 1 {
		m := &live.messages[mi]
		if fast_hit && cy > v.draw_vp.y + v.draw_vp.h + CHAT_CULL_MARGIN {
			if m_reading && v.a.anchor.id != 0 && v.a.anchor.offset == v.scroll.offset {
				an_mi := int(v.a.anchor.id) - 1
				if an_mi >= mi && an_mi < n_msgs {
					ae := v.cache.entries[an_mi]
					anim |= chat_anchor_note(&v.a.anchor, &m_noted, an_mi, base_y + ae.y_off + v.scroll.over - v.vp.y, ae, v.scroll.offset, v.col_w, v.sm, m_reading)
				}
			}
			cy = base_y + v.cache.fast.total_h
			break
		}
		if reply_steered_away(m, mi == grp_live, live.id, mi) { // msg_header.odin
			if !fast_hit && mi < len(v.cache.entries) {
				v.cache.entries[mi].y_off = cy - base_y
				v.cache.entries[mi].total_h = fam_result_h(live, mi)
			}
			if fh := fam_result_h(live, mi); fh > 0 { // family.odin: what a session it opened brought back
				if cy + fh > v.draw_vp.y && cy < v.draw_vp.y + v.draw_vp.h do fam_result_draw(dl, live, mi, v.col_x + v.inset, cy, v.col_w - v.inset, th, mx, my, blocked)
				cy += fh
			}
			continue
		}
		if m.mention.pending || m.mention.failed do any_pending_or_carried = true
		msg_y_start := cy
		if !fast_hit && mi < len(v.cache.entries) {
			v.cache.entries[mi].y_off = msg_y_start - base_y
		}
		if !v.split do search_note_msg_y(mi, msg_y_start + chat_y0 - v.vp.y)
		f_run0, f_seg0: int
		if focused {
			chat_find_note_msg(mi, msg_y_start + chat_y0 - v.vp.y)
			if v.split && m.from_user do split_turns_record(msg_y_start + chat_y0 - v.vp.y) // turn_nav.odin
			f_run0, f_seg0 = v.wi.run_count, v.wi.seg_count
		}
		// Off-screen messages with a known height are skipped: no parse, shaping or draw.
		m_is_last := (mi == n_msgs - 1)
		m_live := mi == grp_live
		_ = m_is_last
		m_look := chat_msg_look(app, live, mi, &m_lay, grp_live) // chat_anchor.odin
		r_head, r_ends := m_look.head, m_look.ends
		m_text_y: f32
		if m.from_user {
			in_reply_run = false
		} else if !in_reply_run || r_head != .Continue {
			run_y_start = msg_y_start
			in_reply_run = true
		}
		if ce, ok := chat_height_cache_get(v.cache, mi, m_look.key); ok && chat_block_offscreen(cy, ce.total_h, v.draw_vp) {
			if !rail_copied && v.rail != nil {
				doc_y := msg_y_start + chat_y0 - v.vp.y
				if m.from_user {
					paired := ""
					if mi + 1 < n_msgs && !live.messages[mi + 1].from_user {
						paired = live.messages[mi + 1].text
					}
					msg_scroller_record_item(v.rail, mi, doc_y, ce.rec_h, m.text, paired)
				} else {
					if m_live && len(subagents_parent_steps(m, live.id, mi)) > 0 do last_had_steps = true
				}
			}
			anim |= chat_anchor_note(&v.a.anchor, &m_noted, mi, cy + v.scroll.over - v.vp.y, ce, v.scroll.offset, v.col_w, v.sm, m_reading)
			cy += ce.total_h + (focused ? cgo_skip(mi, cy + ce.text_y) : 0) // composer_go.odin
			continue
		}
		m_cgo: f32
		m_key := m_look.old ? chat_msg_look_now(app, live, mi, &m_lay, grp_live).key : m_look.key
		prev_cached_h := mi < len(v.cache.entries) ? v.cache.entries[mi].total_h : f32(-1)
		m_waits := g_words_img_waits
		defer {
			total := cy - msg_y_start - m_cgo // what is open in it is added where heights are added up (composer_go.odin)
			me := Chat_Height_Entry{key = m_key, total_h = total, rec_h = m.from_user ? total - USER_TURN_GAP : max(24.0, total), text_y = m_text_y, waiting = g_words_img_waits != m_waits, w = v.col_w, inset = v.inset}
			chat_height_cache_put(v.cache, mi, me)
			if fast_hit && abs(total - prev_cached_h) > 0.01 {
				fast_hit = false
				v.cache.fast.valid = false
			}
			anim |= chat_anchor_note(&v.a.anchor, &m_noted, mi, msg_y_start + v.scroll.over - v.vp.y, me, v.scroll.offset, v.col_w, v.sm, m_reading)
			if focused do chat_find_note_runs(mi, v.wi, f_run0, f_seg0)
		}
		if m.from_user {
			note_bubble_begin(app, live, mi, &app.note_hits[v.zoom])
			defer g_note_run = {}
			hand, hand_q0 := phone_hand_for(app, live.id, m.jid), dl.count // phone_hand.odin
			max_bw := user_bubble_max_w(v.col_w)
			// Attachments: thumbnails + file chips in a row above the bubble (msg_header.odin)
			att_h, u_bub_h, lh, used_w := chat_user_block_h(m, v.col_w, v.sm.body_pt)
			u_ref_mask := user_msg_ref_mask(m)
			att_r := draw_user_attachments(dl, m.attachments[:], v.col_x + v.col_w, cy, max_bw, th, ZOOM_KEY_CHAT | v.zoom << 40 | u64(mi) << 8, u_ref_mask, user_msg_quote_mask(m))
			cy += att_h
			bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw) // msg_header.odin
			bh := u_bub_h
			br := Rect{v.col_x + v.col_w - bw, cy, bw, bh}
			tx := br.x + text_dx
			if bh <= 0 do br = Rect{att_r.x, att_r.y, att_r.w, att_r.h} // attachments only: the row is the message
			u_wrap := max(60.0, max_bw - 28.0)
			u_disp := bh > 0 ? user_msg_display_text(m) : "" // images in place (inline_images.odin)
			u_fold := bh > 0 ? user_fold(u_disp, u_wrap, v.sm.body_pt, lh, m.user_open, m.fold) : User_Fold{} // user_fold.odin
			// The prompt sent from the home is still on its way here (home_send.odin).
			carried := bh > 0 && home_send_take_bubble(live.id, mi, m.text, br, tx, br.y + 9, u_wrap, v.sm.body_pt, lh, u_disp, m.attachments[:], u_fold, view = v.vp)
			if carried do any_pending_or_carried = true
			if bh > 0 do cmd_names_want(app, live, m) // command_pill.odin
			if bh > 0 && !carried {
				if !skin_draw_user_bubble(dl, br, th) do draw_surface(dl, br, 2, USER_BUBBLE_R, th, 0)
			}
			if bh > 0 && !carried {
				user_bubble_draw_content(dl, br, m.text, u_disp, m.attachments[:], ZOOM_KEY_CHAT | v.zoom << 40 | u64(mi) << 8, tx, br.y + 9, u_wrap, v.sm.body_pt, lh, u_fold, th, v.wi, v.sel, focused ? mi : -1, blocked ? -1e6 : mx, blocked ? -1e6 : my)
				if hit := g_note_run.hit; hit != nil {
					anim |= note_source_draw(dl, hit, br, v.vp, th, note_mx, my, app.elapsed_sec)
				}
			}
			if bh > 0 && m.mention.direct do fam_bubble_name(dl, app, m, br, v.col_x, th, mx, my, blocked, focused) // family.odin
			if hand != nil && !carried do phone_hand_note(app, hand, live.id, hand_q0, br, USER_BUBBLE_R, v.draw_vp)
			cy += bh + USER_TURN_GAP
			if focused do msg_actions_user_row(dl, app, live, mi, br, th, mx, my, blocked)
			cy += setup_cards_draw_after_msg(dl, live, mi, v.col_x + v.inset, cy, v.col_w - v.inset, v.vp, th, mx, my, blocked) // setup_card.odin
			if !rail_copied && v.rail != nil {
				// Pair user prompt with next assistant reply for Preview Rail card description (beui.dev spec!)
				paired := ""
				if mi + 1 < n_msgs && !live.messages[mi + 1].from_user {
					paired = live.messages[mi + 1].text
				}
				msg_scroller_record_item(v.rail, mi, msg_y_start + chat_y0 - v.vp.y, att_h + bh, prompt_preview(prompt_strip_side(m.text)), paired)
			}
		} else {
			// Group-chat author: logo in the left gutter on the first reply of a run (msg_header.odin)
			p_th := blades_panel_theme(th)
			pth := &p_th
			rx, rw := v.col_x + v.inset, v.col_w - v.inset // chat_column.odin
			mspec := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : live.model_id)
			m_name := fam_block_name(app, m, mspec.label) // family.odin
			cy = draw_reply_head(dl, r_head, cy, r_head == .Named ? rx : v.col_x, r_head == .Named ? rw : v.col_w, m_name, app.locale, pth)
			paged := turn_pages_on(live, mi) // turn_pages.odin
			headed := !paged && len(m.steps) == 0 && turn_pages_head_only(m)
			reply_y := cy
			r_live := m_live || m.mention.pending
			if r_head != .Continue || paged || turn_pages_done_bound(live, mi) { // a resumed turn carries the turning logo too
				// Steady while live: the ticking "· 4s" and the sidebar's working mark (Core Animation) show the work (idle_ticks.odin)
				logo_y := r_head == .Named ? cy - REPLY_NAME_H : cy
				if r_head != .Named && !paged && !headed && len(m.steps) == 0 && len(m.text) > 0 {
					pad_t, _ := skin_reply_pad(th)
					logo_y += pad_t // level with the words in the balloon
				}
				draw_reply_logo(dl, mspec, r_live ? 0 : msg_timestamp(live.messages[:], mi), rx, logo_y, pth, blocked, paged || turn_pages_done_bound(live, mi) ? turn_pages_mark(pth) : Reply_Mark{scale = 1})
			}
			if focused && r_head == .Named do group_register_name_hit(app, m, rx, cy, m_name)
			cy += reply_content_pad(m, paged || headed || len(m.steps) > 0)

			// iMessage-style cross-agent reply attribution bar (click jumps to child session!)
			if m.mention.is_cross_agent && len(m.mention.reply_to_sender) > 0 && !group_is_block(m) {
				rbar_r, rbar_h, _ := draw_reply_quote_bar(dl, rx, cy, rw, &m.mention, pth, mx, my, blocked)
				if focused && app.reply_hit_count < len(app.reply_hits) && len(m.mention.child_thread_id) > 0 {
					rh := &app.reply_hits[app.reply_hit_count]
					rh^ = Reply_Bar_Hit{r = rbar_r}
					cn := min(len(m.mention.child_thread_id), len(rh.child_tid_buf))
					copy(rh.child_tid_buf[:cn], m.mention.child_thread_id[:cn])
					rh.child_tid_len = cn
					app.reply_hit_count += 1
				}
				cy += rbar_h + 4.0
			}

			is_last := m_live
			is_live_run := m_live
			psteps, pmetas := subagents_parent_steps_meta(m, live.id, mi) // subagents.odin
			tp_box: Tp_Text_Box
			if paged {
				last_had_steps = true
				tp_box = turn_pages_draw(dl, app, live, rx, cy, rw, v.vp, pth, mx, my, blocked)
				cy += turn_pages_h()
			} else if headed {
				hd_args := Work_Log_Args{worked_secs = m.worked_secs, locale = app.locale, still = true, head = turn_pages_head_words(m, app.locale)}
				if lh := turn_pages_done_bound(live, mi) ? turn_pages_leaf_head(live, app.locale) : ""; len(lh) > 0 do hd_args.head = lh
				if turn_pages_done_bound(live, mi) do turn_pages_draw_leaving(dl, app, live, rx, reply_y, rw, v.vp, pth)
				_ = draw_work_log(dl, Rect{rx, cy, rw, WL_HEAD_H}, nil, nil, hd_args, nil, 0, app.elapsed_sec, pth, app.size_tier, mx, my, blocked)
				cy += WL_HEAD_H + TP_DONE_GAP
			} else if len(psteps) > 0 {
				if is_last do last_had_steps = true
				is_open := msg_steps_is_open(m, is_live_run)
				wl_key := subagent_msg_key(live.id, mi)
				wl_sm := sub_slot(wl_key, true)
				psteps = ask_label_steps(m, psteps, wl_sm.parent_src[:], app.locale) // ask_ui.odin
				act_buf: [32]u8
				act_lbl, act_meta: string
				if is_live_run && !agent_activity_card_shown(app, v.ai) do act_lbl, act_meta = agent_activity_display(app, v.ai, act_buf[:])
				wl_args := Work_Log_Args{
					worked_secs = m.worked_secs, running = is_live_run, expanded = is_open, scroll_y = m.steps_scroll_y,
					live_label = act_lbl, live_meta = act_meta, show_loader = r_head == .Continue,
					locale = app.locale, still = g_marks_still,
					thread_id = live.id, msg_idx = mi, cwd = live.cwd,
					open_steps = wl_sm.open_steps[:], src_map = wl_sm.parent_src[:],
					folds = !is_live_run && turn_pages_folds(m), head = turn_pages_head_words(m, app.locale),
				}
				if turn_pages_done_bound(live, mi) {
					if lh := turn_pages_leaf_head(live, app.locale); len(lh) > 0 do wl_args.head = lh
					turn_pages_draw_leaving(dl, app, live, rx, reply_y, rw, v.vp, pth)
				}
				sh, wl_content_h, _ := measure_work_log(psteps, pmetas, rw, wl_args, app.size_tier, wl_sm.open_groups[:])
				steps_sa := is_open && !wl_args.folds ? steps_list_follow(m, live.id, mi, wl_content_h, is_live_run) : nil
				wl_args.scroll_y = m.steps_scroll_y
				wl := draw_work_log(dl, Rect{rx, cy, rw, sh}, psteps, pmetas, wl_args, wl_sm, wl_key, app.elapsed_sec, pth, app.size_tier, mx, my, blocked, steps_sa) // work_log.odin
				tog_r, lst_r, max_sy := wl.toggle_r, wl.list_r, wl.max_scroll_y
				if wl.animating do ambient_anim = true // one pass of the shimmer over a new step
				if focused && app.steps_hit_count < len(app.steps_hits) {
					app.steps_hits[app.steps_hit_count] = Steps_Hit{
						msg_idx      = mi,
						toggle_r     = tog_r,
						list_r       = lst_r,
						max_scroll_y = max_sy,
					}
					app.steps_hit_count += 1
				}
				if is_live_run do idle_label_tick_seconds() // idle_ticks.odin: only its "· 4s" changes (a loader, if shown, runs in Core Animation)
				if wl_args.folds do cy += turn_open_draw(dl, app, live, mi, rx, cy + sh, rw, v.vp, th, mx, my, blocked)
				cy += sh + (wl_args.folds ? TP_DONE_GAP : 10.0)
			}
			if sa_h, sa_anim := subagents_draw(dl, m, live.id, mi, rx, cy, rw, thread_subagents_live(live, mi), th, mx, my, blocked, v.model.provider); sa_h > 0 {
				cy += sa_h
				if sa_anim do ambient_anim = true
			}
			// A reply's words on a balloon of their own (skin.odin); the steps above stay on the canvas.
			balloon := !paged && len(m.text) > 0 && m.text != STEERED_TEXT && m.text != TURN_STOPPED_TEXT && skin_has_balloons(th)
			bln_top, bln_bot: f32
			if balloon do bln_top, bln_bot = skin_reply_pad(th)
			cy += bln_top
			m_text_y = cy - msg_y_start
			if !turn_pages_folds(m) do cy += turn_stopped_line(dl, m, rx, cy, rw, pth, app.locale) // turn_pages.odin
			if tp_box.on { // the words on the front page (drawn on the pale turn-pages card)
				sm_q0 := dl.count
				tp_clip := clip_push(dl, tp_box.clip)
				tp_h := words_layout_or_draw_metal(dl, m.text, is_live_run, rx, tp_box.y, rw, v.sm, th, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked, v.wi, v.sel)
				stream_mask_apply(dl, sm_q0, live.id, mi, len(m.text), is_live_run, text_bottom = tp_box.y + tp_h, rtl = words_doc_is_rtl_cached(m.text), fresh = theme_fresh(th))
				dl.clip = tp_clip
			} else if len(m.text) > 0 && m.text != STEERED_TEXT && !paged && m.text != TURN_STOPPED_TEXT {
				tp_run0, tp_y0 := focused ? v.wi.run_count : 0, cy
				sm_q0 := dl.count
				g_code_wrap_text = code_wrap_text_key(live.id, m) // words_code.odin
				leafing := turn_pages_done_bound(live, mi) && turn_pages_leafing()
				draw_dl := leafing && turn_pages_leaf_hidden() ? nil : dl
				tbl_hits0 := words_tables_hit_count()
				bln_q := balloon ? skin_reply_balloon_begin(draw_dl, th) : -1
				if focused && !leafing { // composer_go.odin: the focused chat's lines can be answered
					cgo_t, cgo_my := cgo_text_begin(dl, v.wi, v.sel, mi, cy, my)
					cgo_h := words_layout_or_draw_metal(dl, m.text, is_live_run, rx, cy, rw, v.sm, pth, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, cgo_my, blocked, v.wi, &cgo_t.sel, chat_tbl_wide) + 8.0
					cy += cgo_h
					g_code_wrap_text = 0
					stream_mask_apply(dl, sm_q0, live.id, mi, len(m.text), is_live_run, text_bottom = cy - 8.0, rtl = words_doc_is_rtl_cached(m.text), fresh = theme_fresh(pth))
					m_cgo = cgo_text_end(dl, v.wi, &cgo_t, cgo_h)
					cy += m_cgo
				} else {
					cy += words_layout_or_draw_metal(draw_dl, m.text, is_live_run, rx, cy, rw, v.sm, pth, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked || leafing, nil, nil, chat_tbl_wide) + 8.0
					g_code_wrap_text = 0
					if draw_dl != nil do stream_mask_apply(dl, sm_q0, live.id, mi, len(m.text), is_live_run, text_bottom = cy - 8.0, rtl = words_doc_is_rtl_cached(m.text), fresh = theme_fresh(pth))
				}
				if balloon {
					skin_reply_balloon_end(draw_dl, bln_q, Rect{rx, tp_y0, skin_reply_words_w(m.text, rw, v.sm.body_pt, th), max(0, cy - 8.0 - tp_y0)}, th)
					cy += bln_bot
				}
				if leafing do words_tables_truncate_hits(tbl_hits0)
				if turn_pages_done_bound(live, mi) {
					if focused && !leafing do turn_pages_proofs(dl, app, live, Rect{rx, tp_y0, rw, cy - 8.0 - tp_y0}, tp_run0, v.vp, pth, mx, my, blocked)
					if draw_dl != nil do turn_pages_answer_aside(dl, sm_q0)
				}
			}
			if turn_pages_done_bound(live, mi) do turn_pages_draw_leaf(dl, app, live, rx, reply_y, rw, v.vp, th, mx, my, blocked)
			if gb_h, gb_anim := group_draw_block_body(dl, app, m, rx, cy, rw, v.sm, pth, mx, my, blocked, nil, v.wi, v.sel, chat_tbl_wide); gb_h > 0 {
				cy += gb_h // a tagged agent's streaming text, its "•••", or why it couldn't reply
				if gb_anim do ambient_anim = true
			}
			if grp_inline && m_live && !last_had_steps {
				cy += draw_reply_thinking_row(dl, app, v.ai, model_spec_by_id(live.model_id), rx, cy, rw, false, pth, blocked) + 8.0
				idle_label_tick_seconds() // idle_ticks.odin: "Thinking · 4s" moves once a second
			}
			cy += ask_answered_rows(dl, m, rx, cy, rw, pth, app.locale, true, ZOOM_KEY_CHAT | v.zoom << 40 | u64(mi) << 8 | 0x80) // ask_ui.odin
			cy += reply_meta_h(r_live || !r_ends) // reserved hover row only on the last reply of a run (msg_header.odin)
			if !focused {
			} else if r_ends {
				msg_actions_assistant_row(dl, app, live, mi, Rect{rx, run_y_start, rw, cy - run_y_start}, cy - REPLY_META_H, rx, rw, v.vp, pth, mx, my, blocked)
			} else {
				_, end_mi := reply_run_bounds(live.messages[:], mi, live.id, live.model_id, grp_live)
				msg_actions_register_row(Rect{rx, msg_y_start, rw, cy - msg_y_start}, end_mi, false)
			}
			cy += setup_cards_draw_after_msg(dl, live, mi, rx, cy, rw, v.vp, th, mx, my, blocked) // setup_card.odin
			cy = msg_y_start + turn_pages_floor(app, live, mi, cy - msg_y_start - m_cgo) + m_cgo // turn_pages.odin; the room opened in it comes on top
		}
	}
	if !rail_copied && !fast_hit && can_fast && !any_pending_or_carried {
		f := &v.cache.fast
		f.valid = true
		f.from = msg_from
		f.count = n_msgs
		f.col_w = v.col_w
		f.reply_inset = v.inset
		f.sm = v.sm
		f.find_room = find_room_val
		f.table_wide = chat_tbl_wide
		f.size_tier = app.size_tier
		f.locale = app.locale
		f.privacy = chat_priv
		f.dirty_ver = app.client.dirty_version
		f.text_epoch = g_msg_text_epoch
		f.vis_rev = chat_vis_rev
		f.code_wrap_rev = chat_cw_rev
		f.tool_det_rev = chat_td_rev
		f.cmd_names_rev = g_cmd_names_rev
		f.code_font_gen = g_code_font_gen
		f.ui_font_gen = g_ui_font_gen
		f.img_gen = chat_img_gen
		f.ui_rev = g_chat_height_ui_rev
		f.total_h = cy - base_y
		clear(&f.rail_items)
		append(&f.rail_items, ..v.rail.items[:])
	}
	if live.running && !last_had_steps && !grp_inline {
		// Working line in the reply's gutter slot; before the reply exists it carries the logo.
		lm := len(live.messages) > 0 ? &live.messages[len(live.messages) - 1] : nil
		pend := lm == nil || lm.from_user
		p_th := blades_panel_theme(th)
		pth := &p_th
		if pend {
			pk := reply_head_for(live.messages[:], live.model_id, live.model_id)
			cy = draw_reply_head(dl, pk, cy, pk == .Named ? v.col_x + v.inset : v.col_x, pk == .Named ? v.col_w - v.inset : v.col_w, v.model.label, app.locale, pth)
		}
		if turn_pages_on(live, n_msgs) { // turn_pages.odin: the reply's place, before it exists
			tp_x := v.col_x + v.inset
			tp_spec := model_spec_by_id(live.model_id)
			if pend do draw_reply_logo(dl, tp_spec, 0, tp_x, cy, pth, blocked, turn_pages_mark(pth))
			_ = turn_pages_draw(dl, app, live, tp_x, cy, v.col_w - v.inset, v.vp, pth, mx, my, blocked)
			cy += turn_pages_h()
		} else {
			cy += draw_reply_thinking_row(dl, app, v.ai, model_spec_by_id(live.model_id), v.col_x + v.inset, cy, v.col_w - v.inset, pend, pth, blocked)
		}
		idle_label_tick_seconds() // idle_ticks.odin
	}
	cy += plan_card_draw(dl, live, v.col_x + v.inset, cy, v.col_w - v.inset, v.sm, th, mx, my, blocked, app.elapsed_sec, v.vp, focused) // agent_events_ui.odin
	cy += setup_cards_draw_trailing(dl, live, v.col_x + v.inset, cy, v.col_w - v.inset, v.vp, th, mx, my, blocked) // setup_card.odin
	cy += limit_draw_banner(dl, app, live, v.col_x + v.inset, cy, v.col_w - v.inset, v.vp, th, mx, my, blocked, focused) // usage_limit.odin
	cy += turn_resume_draw_banner(dl, app, live, v.col_x + v.inset, cy, v.col_w - v.inset, v.vp, th, mx, my, blocked) // turn_resume.odin
	cy += chat_notice_head_draw(dl, app, live, v.col_x + v.inset, cy, v.col_w - v.inset, th) // chat_notice.odin
	cy += chat_error_draw(dl, app, live, v.col_x + v.inset, cy, v.col_w - v.inset, v.sm.body_pt, v.vp, th, mx, my, blocked) // chat_error_card.odin
	cgo_k0 = dl.count
	if focused || len(live.queued) > 0 { // queue_chat.odin
		q_spare: Composer_Followup_Hit
		qh, q_anim := queue_chat_draw(dl, live, v.comp, v.col_x, cy, v.col_w, v.sm.body_pt, th, mx, my, blocked, focused ? &app.composer_followup_hit : &q_spare, focused)
		cy += qh
		anim |= q_anim
	}
	cgo_k1 = dl.count
	if focused do turn_pages_draw_proof(dl, app, live, v.col_x + v.inset, v.col_w - v.inset, v.vp, th)
	if turn_pages_moving() do anim = true
	if focused do copy_sheen_text(dl, v.wi, live.id, th) // copy_sheen.odin
	phone_hand_lift(dl, th) // phone_hand.odin: one compare unless something just came from the phone
	return
}

// A split pane's reply indent: its lane is the pane, its column is the pane's body.
split_pane_inset :: proc(vis: ^Split_Visual_State, pi: int) -> f32 {
	if pi < 0 || pi >= MAX_SPLIT_PANES do return 0
	return chat_reply_inset(vis.pane_rects[pi].x, split_body_x(vis, pi)) // chat_column.odin, split_motion.odin
}

package diri

import "core:fmt"
import "core:math"
import "core:testing"

// ── Native Metal Usage Graphs & Analytics Dashboard ──────────────────────────
// Inspired by Diri 1.0 (`diri-app/src/usage_page.rs`):
//   - Range selector: Today (24h) | 7 days | 30 days
//   - Metric toggle:  Cost ($) | Tokens
//   - Hero API cost + provider share bars (Claude, Codex, Gemini, Pi, OpenCode)
//   - Interactive stacked vertical bar chart with live hover tooltip readout
//   - 5-column KPI strip (Processed tokens, Cached input, Uncached, Output, Cache savings)
//   - Top Models breakdown table with authentic provider brand SVG logos + share bars
//   - Compact 24h sparkline + "View full graphs →" footer inside sidebar popover

Usage_View_State :: struct {
	range_mode:     int,  // 0 = Today (24h), 1 = 7 days (default), 2 = 30 days
	show_tokens:    bool, // false = Cost ($), true = Tokens
	hover_bar:      int,
	range_rects:    [3]Rect,
	metric_rects:   [2]Rect,
	chart_plot_r:   Rect,
	open_full_r:    Rect, // Clickable button in sidebar Usage popover -> Settings > Usage
}

usage_view_init :: proc(uv: ^Usage_View_State) {
	uv^ = Usage_View_State{
		range_mode = 1, // Default to 7 days like Diri 1.0!
		hover_bar  = -1,
	}
}

usage_provider_chart_color :: proc(p: Usage_Provider, th: ^Theme) -> Color {
	switch p {
	case .Claude:   return rgba_hex(0xCF876D) // Official Diri 1.0 warm terracotta
	case .Codex:    return th.dark ? rgba_hex(0x60A5FA) : rgba_hex(0x2563EB)
	case .Gemini:   return th.dark ? rgba_hex(0xA78BFA) : rgba_hex(0x7C3AED)
	case .Pi:       return th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)
	case .OpenCode: return th.dark ? rgba_hex(0xFBBF24) : rgba_hex(0xD97706)
	case .Grok:     return th.dark ? rgba_hex(0x38BDF8) : rgba_hex(0x0284C7)
	}
	return th.text_muted
}

Usage_Agg_View :: struct {
	total:       Usage_Bucket,
	by_provider: [Usage_Provider]Usage_Bucket,
	active_days: int,
	bar_count:   int,
	bars:        [USAGE_HISTORY_DAYS][Usage_Provider]Usage_Bucket,
	bar_unix:    [USAGE_HISTORY_DAYS]i64,
	is_hourly:   bool,
}

usage_build_agg_view :: proc(s: ^Usage_Today_Summary, range_mode: int) -> Usage_Agg_View {
	v: Usage_Agg_View
	if range_mode == 0 {
		// Today (24 hourly bars!)
		v.is_hourly = true
		v.bar_count = 24
		v.active_days = 1
		for h in 0 ..< 24 {
			v.bar_unix[h] = s.day_start_unix + i64(h) * 3600
			for p in Usage_Provider {
				b := s.today_hours[h][p]
				v.bars[h][p] = b
				usage_bucket_add(&v.by_provider[p], b)
				usage_bucket_add(&v.total, b)
			}
		}
		// Fallback if hourly buckets are empty (e.g., synthetic summary without timestamps)
		if usage_bucket_total_tokens(v.total) == 0 && usage_bucket_total_tokens(s.total) > 0 {
			v.total = s.total
			v.by_provider = s.by_provider
		}
		return v
	}

	n_days := (range_mode == 1) ? 7 : USAGE_HISTORY_DAYS
	start_d := USAGE_HISTORY_DAYS - n_days
	v.bar_count = n_days
	for i in 0 ..< n_days {
		d := start_d + i
		v.bar_unix[i] = s.days[d].day_unix
		day_toks: i64 = 0
		for p in Usage_Provider {
			b := s.days[d].by_provider[p]
			v.bars[i][p] = b
			usage_bucket_add(&v.by_provider[p], b)
			usage_bucket_add(&v.total, b)
			day_toks += usage_bucket_total_tokens(b)
		}
		if day_toks > 0 do v.active_days += 1
	}
	if v.active_days < 1 do v.active_days = 1
	return v
}

usage_bar_value :: proc(b: Usage_Bucket, show_tokens: bool) -> f64 {
	return show_tokens ? f64(usage_bucket_total_tokens(b)) : b.cost_usd
}

// Handles clicks inside Settings > Usage pane (range pills + Cost/Tokens toggle)
usage_view_handle_click :: proc(uv: ^Usage_View_State, mx, my: f32) -> bool {
	for i in 0 ..< 3 {
		if uv.range_rects[i].w > 0 && rect_contains(uv.range_rects[i], mx, my) {
			uv.range_mode = i
			return true
		}
	}
	for i in 0 ..< 2 {
		if uv.metric_rects[i].w > 0 && rect_contains(uv.metric_rects[i], mx, my) {
			uv.show_tokens = (i == 1)
			return true
		}
	}
	return false
}

@(private = "file")
draw_usage_seg_pill :: proc(
	dl: ^Draw_List,
	bar, r: Rect,
	first, last: bool,
	label: string,
	active, hovered: bool,
	th: ^Theme,
) {
	if !skin_draw_segment(dl, bar, r, first, last, active, hovered, th, r.h * 0.5, 2.0) {
		if active {
			draw_rect(dl, r, th.active_fill, r.h * 0.5)
		} else if hovered {
			draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		}
	}
	fg := skin_tab_fg(th, active, hovered, active ? th.text : (hovered ? th.text_secondary : th.text_muted))
	draw_text_center(dl, label, r, 11.5, fg, .Regular)
}

// Renders the complete Usage Graphs Dashboard inside the Settings right pane!
draw_usage_settings_page :: proc(
	dl: ^Draw_List,
	pane: Rect,
	s: ^Usage_Today_Summary,
	uv: ^Usage_View_State,
	th: ^Theme,
	mx, my: f32,
	interactive: bool,
) -> (cursor_pointer: bool) {
	px := pane.x + 28.0
	pw := max(260.0, pane.w - 56.0)
	agg := usage_build_agg_view(s, uv.range_mode)
	loc := g_app.locale

	// ── 1. Top Control Strip: Date Range Subtitle + [Today | 7d | 30d] + [Cost | Tokens] ──
	top_y := pane.y + 60.0
	sub_buf: [160]u8
	sub_str: string
	if !s.scanned {
		sub_str = tr(loc, .Us_Loading)
	} else if uv.range_mode == 0 {
		db: [24]u8
		sub_str = fmt.bprintf(sub_buf[:], "%s", usage_format_day_label(s.day_start_unix, db[:]))
	} else {
		d0: [24]u8
		d1: [24]u8
		sub_str = fmt.bprintf(
			sub_buf[:],
			"%s – %s",
			usage_format_day_label(agg.bar_unix[0], d0[:]),
			usage_format_day_label(agg.bar_unix[max(0, agg.bar_count - 1)], d1[:]),
		)
	}
	if skipped := usage_summary_files_skipped(s); s.scanned && skipped > 0 {
		// The per-provider file budget keeps scans fast; say so instead of dropping history silently.
		full_b: [200]u8
		sub_str = fmt.bprintf(full_b[:], "%s · %s", sub_str, fmt.tprintf(tr(loc, .Us_Files_Skipped), skipped))
		draw_text_ellipsized(dl, sub_str, px, Rect{px, top_y, max(80, pw - 290), 26}, max(80, pw - 290), 11.5, th.text_muted, .Regular)
	} else {
		draw_text_ellipsized(dl, sub_str, px, Rect{px, top_y, max(80, pw - 290), 26}, max(80, pw - 290), 11.5, th.text_muted, .Regular)
	}

	// Right-aligned pill controls: [Today | 7d | 30d]  [Cost | Tokens]
	pill_h: f32 = 24.0
	m_labels := [2]string{tr(loc, .Us_Cost), tr(loc, .Us_Tokens)}
	m_ws := [2]f32{measure_text(m_labels[0], 11.5, .Regular) + 22.0, measure_text(m_labels[1], 11.5, .Regular) + 22.0}
	r_labels := [3]string{tr(loc, .Us_Today), tr(loc, .Us_7d), tr(loc, .Us_30d)}
	r_ws := [3]f32{measure_text(r_labels[0], 11.5, .Regular) + 22.0, measure_text(r_labels[1], 11.5, .Regular) + 22.0, measure_text(r_labels[2], 11.5, .Regular) + 22.0}

	mx_right := px + pw
	m_grp_w := m_ws[0] + m_ws[1] + 6.0
	m_grp_r := Rect{mx_right - m_grp_w, top_y + 1.0, m_grp_w, pill_h + 4.0}
	if !skin_draw_segmented_bar(dl, m_grp_r, th) do draw_rect(dl, m_grp_r, th.hover_fill, m_grp_r.h * 0.5)
	cx_m := m_grp_r.x + 2.0
	for i in 0 ..< 2 {
		rr := Rect{cx_m, m_grp_r.y + 2.0, m_ws[i], pill_h}
		uv.metric_rects[i] = rr
		hov := interactive && rect_contains(rr, mx, my)
		if hov do cursor_pointer = true
		draw_usage_seg_pill(dl, m_grp_r, rr, i == 0, i == 1, m_labels[i], (i == 1) == uv.show_tokens, hov, th)
		cx_m += m_ws[i] + 2.0
	}

	r_grp_w := r_ws[0] + r_ws[1] + r_ws[2] + 8.0
	r_grp_r := Rect{m_grp_r.x - 10.0 - r_grp_w, top_y + 1.0, r_grp_w, pill_h + 4.0}
	if !skin_draw_segmented_bar(dl, r_grp_r, th) do draw_rect(dl, r_grp_r, th.hover_fill, r_grp_r.h * 0.5)
	cx_r := r_grp_r.x + 2.0
	for i in 0 ..< 3 {
		rr := Rect{cx_r, r_grp_r.y + 2.0, r_ws[i], pill_h}
		uv.range_rects[i] = rr
		hov := interactive && rect_contains(rr, mx, my)
		if hov do cursor_pointer = true
		draw_usage_seg_pill(dl, r_grp_r, rr, i == 0, i == 2, r_labels[i], uv.range_mode == i, hov, th)
		cx_r += r_ws[i] + 2.0
	}

	// ── 2. Hero Row: Left Summary + Provider Share Bars | Right Interactive Stacked Bar Chart ──
	hero_y := top_y + 46.0
	hero_h: f32 = 212.0
	left_w := min(f32(226.0), pw * 0.34)
	chart_x := px + left_w + 22.0
	chart_w := max(180.0, (px + pw) - chart_x)

	// Left Hero Stat
	tot_toks := usage_bucket_total_tokens(agg.total)
	has_billed := agg.total.billed_cost_usd > 0.0001
	has_est := agg.total.estimated_cost_usd > 0.0001 || (!has_billed && agg.total.cost_usd > 0.0001)
	hero_lbl: string
	if uv.show_tokens {
		hero_lbl = tr(loc, .Us_Tokens)
	} else if has_billed && has_est {
		hero_lbl = tr(loc, .Us_Total_Cost)
	} else if has_billed {
		hero_lbl = tr(loc, .Us_Billed_Cost)
	} else {
		hero_lbl = tr(loc, .Us_Est_Cost)
	}
	draw_text_ellipsized(dl, hero_lbl, px, Rect{px, hero_y, left_w, 16}, left_w, 12.0, th.text_secondary, .Regular)

	val_buf: [32]u8
	hero_val := uv.show_tokens ? usage_format_tokens(val_buf[:], tot_toks) : usage_format_bucket_cost(val_buf[:], agg.total)
	draw_text_ellipsized(dl, hero_val, px, Rect{px, hero_y + 20, left_w, 36}, left_w, 30.0, th.text, .Medium)
	hero_note_b: [80]u8
	hero_note := tr(loc, .Us_Api_Prices)
	if agg.total.unpriced_tokens > 0 {
		ub: [20]u8
		hero_note = s.prices_count == 0 ? tr(loc, .Us_Prices_Not_Loaded) : fmt.bprintf(hero_note_b[:], tr(loc, .Us_Unpriced), usage_format_tokens(ub[:], agg.total.unpriced_tokens))
	} else if has_billed && has_est {
		bb, eb: [20]u8
		est_v := agg.total.estimated_cost_usd > 0 ? agg.total.estimated_cost_usd : max(0.0, agg.total.cost_usd - agg.total.billed_cost_usd)
		hero_note = fmt.bprintf(hero_note_b[:], tr(loc, .Us_Billed_Mixed), usage_format_cost(bb[:], agg.total.billed_cost_usd), usage_format_cost(eb[:], est_v))
	} else if has_billed {
		hero_note = tr(loc, .Us_Billed_Note)
	}
	note_r := Rect{px, hero_y + 56, min(left_w, measure_text(hero_note, 10.5, .Regular) + 4), 16}
	draw_text_ellipsized(dl, hero_note, px, note_r, left_w, 10.5, th.text_muted, .Regular)
	// Price freshness lives in the note's tooltip instead of its own line.
	if s.prices_count > 0 && s.prices_updated_unix > 0 {
		db: [24]u8
		tip(note_r, fmt.tprintf(tr(loc, .Us_Prices_Updated), usage_format_day_label(usage_local_day_unix(s.prices_updated_unix, s.day_start_unix), db[:])), "", 0, !interactive)
	} else if !has_billed {
		tip(note_r, tr(loc, .Us_Prices_Not_Loaded), "", 0, !interactive)
	}

	// Provider Share Bars (sorted by active usage descending, up to 4 rows cleanly in hero)
	prov_order: [len(Usage_Provider)]Usage_Provider
	prov_n := 0
	for p in Usage_Provider {
		pb := agg.by_provider[p]
		p_toks := usage_bucket_total_tokens(pb)
		if p_toks == 0 && pb.cost_usd < 0.0001 && p != .Claude && p != .Codex do continue
		prov_order[prov_n] = p
		prov_n += 1
	}
	for i := 1; i < prov_n; i += 1 {
		key := prov_order[i]
		kv := usage_bar_value(agg.by_provider[key], uv.show_tokens)
		j := i - 1
		for j >= 0 && usage_bar_value(agg.by_provider[prov_order[j]], uv.show_tokens) < kv {
			prov_order[j + 1] = prov_order[j]
			j -= 1
		}
		prov_order[j + 1] = key
	}
	py := hero_y + 82.0
	row_step: f32 = prov_n >= 4 ? 32.0 : 36.0
	for pi in 0 ..< min(prov_n, 4) {
		p := prov_order[pi]
		pb := agg.by_provider[p]
		p_toks := usage_bucket_total_tokens(pb)

		share: f64 = 0
		if uv.show_tokens {
			if tot_toks > 0 do share = clamp(f64(p_toks) / f64(tot_toks), 0.0, 1.0)
		} else {
			if agg.total.cost_usd > 0 do share = clamp(pb.cost_usd / agg.total.cost_usd, 0.0, 1.0)
		}

		pcol := usage_provider_chart_color(p, th)
		lid := usage_provider_logo_id(p)
		if lid != .None {
			draw_agent_logo(dl, lid, px + 6.0, py + 8.0, 11.5, pcol)
		} else {
			draw_rect(dl, Rect{px + 2, py + 4, 8, 8}, pcol, 4.0)
		}
		draw_text_ellipsized(dl, usage_provider_name(p), px + 18.0, Rect{px + 18.0, py, left_w - 82, 16}, left_w - 82, 11.5, th.text, .Regular)
		pvb: [24]u8
		pvs_raw := uv.show_tokens ? usage_format_tokens(pvb[:], p_toks) : usage_format_bucket_cost(pvb[:], pb)
		p_est_only := !uv.show_tokens && has_billed && pb.billed_cost_usd <= 0.0001 && pb.cost_usd > 0.0001
		pvs_b: [28]u8
		pvs := p_est_only ? fmt.bprintf(pvs_b[:], "~%s", pvs_raw) : pvs_raw
		pr := Rect{px, py, left_w, 16}
		draw_text_right(dl, pvs, pr, 0.0, 11.5, th.text, .Mono)
		if !uv.show_tokens && pb.cost_usd > 0.0001 {
			if pb.billed_cost_usd > 0.0001 && pb.estimated_cost_usd > 0.0001 {
				bb, eb: [16]u8
				tip(pr, fmt.tprintf(tr(loc, .Us_Billed_Mixed), usage_format_cost(bb[:], pb.billed_cost_usd), usage_format_cost(eb[:], pb.estimated_cost_usd)), "", 0, !interactive)
			} else if pb.billed_cost_usd > 0.0001 {
				tip(pr, tr(loc, .Us_Billed_Note), "", 0, !interactive)
			} else {
				tip(pr, tr(loc, .Us_Api_Prices), "", 0, !interactive)
			}
		}

		// Track + colored share fill
		tr_bar := Rect{px, py + 19.0, left_w, 4.0}
		draw_rect(dl, tr_bar, th.hover_fill, 2.0)
		if share > 0.004 {
			draw_rect(dl, Rect{tr_bar.x, tr_bar.y, max(4.0, tr_bar.w * f32(share)), tr_bar.h}, pcol, 2.0)
		}

		py += row_step
	}

	// Right Interactive Stacked Bar Chart Card
	card_r := Rect{chart_x, hero_y - 8.0, chart_w, hero_h}

	// Chart Header ("Daily cost" / "Hourly cost" + Peak readout)
	max_bar_val: f64 = 0
	for i in 0 ..< agg.bar_count {
		sv: f64 = 0
		for p in Usage_Provider {
			sv += usage_bar_value(agg.bars[i][p], uv.show_tokens)
		}
		if sv > max_bar_val do max_bar_val = sv
	}

	pk_b: [24]u8
	pk_lbl_b: [40]u8
	pk_val_s := uv.show_tokens ? usage_format_tokens(pk_b[:], i64(max_bar_val)) : usage_format_cost(pk_b[:], max_bar_val)
	pk_s := fmt.bprintf(pk_lbl_b[:], tr(loc, .Us_Peak), pk_val_s)
	draw_text_right(dl, pk_s, Rect{card_r.x, card_r.y + 10, card_r.w, 18}, 0.0, 10.5, th.text_muted, .Regular)

	// Plot area with 3 whisper-soft horizontal gridlines
	plot_r := Rect{card_r.x, card_r.y + 36.0, max(60.0, card_r.w), 150.0}
	uv.chart_plot_r = plot_r
	grid_c := th.border
	grid_c[3] *= 0.55
	draw_rect(dl, Rect{plot_r.x, plot_r.y, plot_r.w, 1.0}, grid_c)
	draw_rect(dl, Rect{plot_r.x, plot_r.y + plot_r.h * 0.5, plot_r.w, 1.0}, grid_c)
	draw_rect(dl, Rect{plot_r.x, plot_r.y + plot_r.h, plot_r.w, 1.0}, th.border)

	// Stacked provider bars + hover detection
	uv.hover_bar = -1
	if agg.bar_count > 0 {
		gap: f32 = (agg.bar_count >= 24) ? 2.5 : 8.0
		slot_w := (plot_r.w - gap * f32(agg.bar_count - 1)) / f32(agg.bar_count)
		bar_w := max(2.0, slot_w)

		for i in 0 ..< agg.bar_count {
			bx := plot_r.x + f32(i) * (slot_w + gap)
			col_r := Rect{bx - gap * 0.5, plot_r.y, slot_w + gap, plot_r.h}
			hov := interactive && rect_contains(col_r, mx, my)
			if hov {
				uv.hover_bar = i
				draw_rect(dl, Rect{bx, plot_r.y, bar_w, plot_r.h}, th.hover_fill, 3.0)
			}

			// Stack providers bottom-to-top
			cur_bot := plot_r.y + plot_r.h
			bar_tot: f64 = 0
			for p in Usage_Provider {
				bar_tot += usage_bar_value(agg.bars[i][p], uv.show_tokens)
			}
			if max_bar_val > 0 && bar_tot > 0 {
				total_px := f32((bar_tot / max_bar_val) * f64(plot_r.h - 4.0))
				total_px = max(2.0, total_px)
				rem_px := total_px
				for p in Usage_Provider {
					pv := usage_bar_value(agg.bars[i][p], uv.show_tokens)
					if pv <= 0 do continue
					seg_h := f32((pv / bar_tot) * f64(total_px))
					if seg_h < 1.5 && rem_px >= 1.5 do seg_h = 1.5
					if seg_h > rem_px do seg_h = rem_px
					pcol := usage_provider_chart_color(p, th)
					if uv.hover_bar >= 0 && uv.hover_bar != i {
						pcol[3] *= 0.55
					}
					rad: f32 = (rem_px - seg_h < 0.5) ? min(3.0, bar_w * 0.4) : 0.0
					draw_rect(dl, Rect{bx, cur_bot - seg_h, bar_w, seg_h}, pcol, rad)
					cur_bot -= seg_h
					rem_px -= seg_h
				}
			} else {
				// Whisper baseline tick on empty days so the timeline reads clearly
				zero_c := th.border
				zero_c[3] *= 0.65
				draw_rect(dl, Rect{bx, plot_r.y + plot_r.h - 2.0, bar_w, 2.0}, zero_c, 1.0)
			}
		}

		// Bottom X-axis labels + compact provider legend
		ax_y := plot_r.y + plot_r.h + 6.0
		if agg.is_hourly {
			draw_text_ellipsized(dl, "00:00", plot_r.x, Rect{plot_r.x, ax_y, 44, 14}, 44, 10.0, th.text_muted, .Mono)
			draw_text_center(dl, "12:00", Rect{plot_r.x, ax_y, plot_r.w, 14}, 10.0, th.text_muted, .Mono)
			draw_text_right(dl, "23:00", Rect{plot_r.x, ax_y, plot_r.w, 14}, 0, 10.0, th.text_muted, .Mono)
		} else {
			l0: [24]u8
			l1: [24]u8
			draw_text_ellipsized(dl, usage_format_day_label(agg.bar_unix[0], l0[:]), plot_r.x, Rect{plot_r.x, ax_y, 64, 14}, 64, 10.0, th.text_muted, .Regular)
			draw_text_right(dl, usage_format_day_label(agg.bar_unix[agg.bar_count - 1], l1[:]), Rect{plot_r.x, ax_y, plot_r.w, 14}, 0, 10.0, th.text_muted, .Regular)
		}

		// Live floating hover readout pill above the hovered bar!
		if uv.hover_bar >= 0 && uv.hover_bar < agg.bar_count {
			hi := uv.hover_bar
			hb: Usage_Bucket
			for p in Usage_Provider do usage_bucket_add(&hb, agg.bars[hi][p])
			lbl_b: [24]u8
			c_b: [20]u8
			t_b: [20]u8
			tip_b: [96]u8
			dstr := agg.is_hourly ? fmt.bprintf(lbl_b[:], "%02d:00", hi) : usage_format_day_label(agg.bar_unix[hi], lbl_b[:])
			tip_s := fmt.bprintf(
				tip_b[:],
				"%s · %s · %s tok",
				dstr,
				usage_format_bucket_cost(c_b[:], hb),
				usage_format_tokens(t_b[:], usage_bucket_total_tokens(hb)),
			)
			tw := measure_text(tip_s, 11.0, .Mono) + 18.0
			bx_mid := plot_r.x + f32(hi) * (slot_w + gap) + bar_w * 0.5
			tx := clamp(bx_mid - tw * 0.5, card_r.x + 8.0, card_r.x + card_r.w - tw - 8.0)
			tr := Rect{tx, card_r.y + 28.0, tw, 24.0}
			draw_elevated_surface(dl, tr, surface_color(th, 4), 8.0, th.dark, true)
			draw_text_center(dl, tip_s, tr, 11.0, th.text, .Mono)
		}
	}

	// ── 3. Four plain figures, no box ──
	kpi_y := hero_y + hero_h + 4.0
	kpi_h: f32 = 48.0
	k_b0, k_b1, k_b2, k_b3: [24]u8
	sv_b, sv_v: [32]u8
	saved := agg.total.cache_read_savings_usd > 0.005 ? fmt.bprintf(sv_b[:], tr(loc, .Us_Saved), usage_format_cost(sv_v[:], agg.total.cache_read_savings_usd)) : ""
	kpis := [4]struct { title, val, sub: string }{
		{tr(loc, .Us_Input), usage_format_tokens(k_b0[:], agg.total.input_tokens), ""},
		{tr(loc, .Us_Output), usage_format_tokens(k_b1[:], agg.total.output_tokens), ""},
		{tr(loc, .Us_Cached), usage_format_tokens(k_b2[:], agg.total.cache_read_tokens), saved},
		{tr(loc, .Us_Turns), fmt.bprintf(k_b3[:], "%d", agg.total.turns), ""},
	}
	cell_w := pw / 4.0
	for ki in 0 ..< 4 {
		cx := px + f32(ki) * cell_w
		cw := max(40.0, cell_w - 16.0)
		draw_text_ellipsized(dl, kpis[ki].title, cx, Rect{cx, kpi_y, cw, 14}, cw, 11.0, th.text_muted, .Regular)
		val_w := min(cw, measure_text(kpis[ki].val, 15.0, .Medium) + 2.0)
		draw_text_ellipsized(dl, kpis[ki].val, cx, Rect{cx, kpi_y + 18.0, cw, 20}, cw, 15.0, th.text, .Medium)
		if len(kpis[ki].sub) > 0 {
			sx := cx + val_w + 8.0
			draw_text_ellipsized(dl, kpis[ki].sub, sx, Rect{sx, kpi_y + 20.0, max(20, cw - val_w - 8.0), 18}, max(20, cw - val_w - 8.0), 11.0, th.text_muted, .Regular)
		}
	}

	// ── 3b. Plan Limits & Reset Countdowns (Claude, Codex, Gemini/Antigravity, Grok) ──
	// Appears only when at least one provider has live quota readings.
	tbl_y := kpi_y + kpi_h + 18.0
	now_u := diri_now_unix()
	Lim_Col :: struct {
		pl:   ^Provider_Limits,
		prov: Usage_Provider,
		n:    int,
	}
	lim_cols: [4]Lim_Col
	lim_col_n := 0
	max_lim_rows := 0
	open :: proc(p: Agent_Provider) -> ^Provider_Limits {pl, _ := limits_open(p); return pl}
	lim_provs := [4]struct { pl: ^Provider_Limits, prov: Usage_Provider }{
		{open(.Claude), .Claude},
		{open(.Codex), .Codex},
		{open(.Gemini), .Gemini},
		{open(.Grok), .Grok},
	}
	for lp in lim_provs {
		ln := limits_live_count(lp.pl, now_u)
		if ln <= 0 do continue
		lim_cols[lim_col_n] = Lim_Col{pl = lp.pl, prov = lp.prov, n = min(ln, 3)}
		if lim_cols[lim_col_n].n > max_lim_rows do max_lim_rows = lim_cols[lim_col_n].n
		lim_col_n += 1
	}
	if lim_col_n > 0 {
		draw_text_ellipsized(dl, "Plan limits", px, Rect{px, tbl_y, pw, 16}, pw, 11.0, th.text_muted, .Regular)
		draw_rect(dl, Rect{px, tbl_y + 20.0, pw, 1.0}, th.border)
		ly := tbl_y + 28.0
		col_gap: f32 = 22.0
		lcol_w := (pw - col_gap * f32(lim_col_n - 1)) / f32(lim_col_n)
		for ci in 0 ..< lim_col_n {
			lc := lim_cols[ci]
			cx := px + f32(ci) * (lcol_w + col_gap)
			pcol := usage_provider_chart_color(lc.prov, th)
			if lid := usage_provider_logo_id(lc.prov); lid != .None {
				draw_agent_logo(dl, lid, cx + 6.0, ly + 8.0, 11.5, pcol)
			}
			draw_text_ellipsized(dl, usage_provider_name(lc.prov), cx + 18.0, Rect{cx + 18.0, ly, max(40, lcol_w - 18.0), 16.0}, max(40, lcol_w - 18.0), 12.0, th.text, .Medium)

			wy := ly + 22.0
			drawn_w := 0
			for wi in 0 ..< lc.pl.count {
				if drawn_w >= 3 do break
				w := &lc.pl.windows[wi]
				if !limit_window_live(w, now_u) do continue
				warn := w.limited || w.used_pct >= 90
				wr := Rect{cx, wy, lcol_w, 16.0}
				dbuf: [48]u8
				detail := limits_window_countdown_detail(dbuf[:], w, now_u)
				dw := measure_text(detail, 11.0, .Mono) + 12.0
				draw_text_ellipsized(dl, limit_window_label(w), cx, wr, max(36.0, lcol_w - dw), 11.5, th.text_secondary, .Regular)
				draw_text_right(dl, detail, wr, 0.0, 11.0, warn ? th.status_waiting : th.text_muted, .Mono)
				if w.resets_at > now_u {
					rbuf: [32]u8
					rs := limits_format_reset(rbuf[:], w.resets_at, now_u)
					if len(rs) > 0 {
						tip(Rect{cx, wy, lcol_w, 24.0}, fmt.tprintf("Resets %s", rs), "", 8800 + ci * 8 + drawn_w, !interactive)
					}
				}
				track := Rect{cx, wy + 18.0, lcol_w, 3.0}
				draw_rect(dl, track, th.border, 1.5)
				frac := w.limited ? 1.0 : f32(max(0.0, w.used_pct) / 100.0)
				if frac > 0.001 {
					draw_rect(dl, Rect{track.x, track.y, max(3.0, track.w * frac), track.h}, warn ? th.status_waiting : pcol, 1.5)
				}
				wy += 28.0
				drawn_w += 1
			}
		}
		tbl_y = ly + 22.0 + f32(max_lim_rows) * 28.0 + 14.0
	}

	// ── 4. Top Models Breakdown Table ──

	// Aggregate & sort top models for the selected range
	Model_Agg :: struct {
		idx:       int,
		cost:      f64,
		billed:    f64,
		estimated: f64,
		toks:      i64,
		unpriced:  i64,
	}
	ranked: [USAGE_MAX_MODELS]Model_Agg
	r_cnt := 0
	start_d := (uv.range_mode == 0) ? (USAGE_HISTORY_DAYS - 1) : ((uv.range_mode == 1) ? (USAGE_HISTORY_DAYS - 7) : 0)
	for mi in 0 ..< s.model_count {
		mc, mb, me: f64 = 0, 0, 0
		mt, mu: i64 = 0, 0
		for d in start_d ..< USAGE_HISTORY_DAYS {
			mc += s.models[mi].days_cost[d]
			mb += s.models[mi].days_billed[d]
			me += s.models[mi].days_estimated[d]
			mt += s.models[mi].days_toks[d]
			mu += s.models[mi].days_unpriced_toks[d]
		}
		if mt <= 0 && mc <= 0.0001 do continue
		ranked[r_cnt] = Model_Agg{idx = mi, cost = mc, billed = mb, estimated = me, toks = mt, unpriced = mu}
		r_cnt += 1
	}
	// Simple insertion sort descending by cost (or tokens)
	for i := 1; i < r_cnt; i += 1 {
		key := ranked[i]
		j := i - 1
		for j >= 0 && (uv.show_tokens ? (ranked[j].toks < key.toks) : (ranked[j].cost < key.cost)) {
			ranked[j + 1] = ranked[j]
			j -= 1
		}
		ranked[j + 1] = key
	}

	hdr_y := tbl_y
	col_cost_x := px + pw - 210.0
	col_share_x := px + pw - 130.0
	col_tok_x := px + pw - 64.0
	draw_text_ellipsized(dl, tr(loc, .Us_Models), px, Rect{px, hdr_y, 220, 16}, 220, 11.0, th.text_muted, .Regular)
	draw_text_right(dl, tr(loc, .Us_Cost), Rect{col_cost_x, hdr_y, 64, 16}, 0, 11.0, th.text_muted, .Regular)
	draw_text_right(dl, tr(loc, .Us_Share), Rect{col_share_x, hdr_y, 52, 16}, 0, 11.0, th.text_muted, .Regular)
	draw_text_right(dl, tr(loc, .Us_Tokens), Rect{col_tok_x, hdr_y, 64, 16}, 0, 11.0, th.text_muted, .Regular)
	draw_rect(dl, Rect{px, hdr_y + 20.0, pw, 1.0}, th.border)

	ry := hdr_y + 24.0
	max_rows := min(r_cnt, max(1, int((pane.y + pane.h - ry - 12.0) / 30.0)))
	if r_cnt == 0 {
		draw_text_ellipsized(dl, tr(loc, .Us_No_Usage), px, Rect{px, ry + 6.0, pw, 18}, pw, 12.0, th.text_muted, .Regular)
	} else {
		for ri in 0 ..< min(r_cnt, max_rows) {
			rm := ranked[ri]
			mrow := &s.models[rm.idx]
			pcol := usage_provider_chart_color(mrow.provider, th)
			lid := usage_provider_logo_id(mrow.provider)
			if lid != .None {
				draw_agent_logo(dl, lid, px + 8.0, ry + 14.0, 12.0, pcol)
			}
			mname := string(mrow.name_buf[:mrow.name_len])
			draw_text_ellipsized(dl, mname, px + 22.0, Rect{px + 22.0, ry, max(60, col_cost_x - px - 28), 28}, max(60, col_cost_x - px - 28), 12.0, th.text, .Regular)

			cb: [24]u8
			sb: [16]u8
			tb: [20]u8
			share := (agg.total.cost_usd > 0) ? clamp(rm.cost / agg.total.cost_usd * 100.0, 0.0, 100.0) : 0.0
			// A model with no LiteLLM price shows its tokens but "—" for cost and share.
			m_bucket := Usage_Bucket{cost_usd = rm.cost, billed_cost_usd = rm.billed, estimated_cost_usd = rm.estimated, unpriced_tokens = rm.unpriced}
			all_unpriced := rm.unpriced > 0 && rm.cost <= 0
			c_raw := usage_format_bucket_cost(cb[:], m_bucket)
			m_est_only := has_billed && !all_unpriced && rm.billed <= 0.0001 && rm.cost > 0.0001
			c_disp_b: [28]u8
			c_disp := m_est_only ? fmt.bprintf(c_disp_b[:], "~%s", c_raw) : c_raw
			cost_r := Rect{col_cost_x, ry, 64, 28}
			draw_text_right(dl, c_disp, cost_r, 0, 11.5, all_unpriced ? th.text_muted : (rm.billed > 0.0001 ? th.text : th.text_secondary), .Mono)
			if !all_unpriced && rm.cost > 0.0001 {
				if rm.billed > 0.0001 && rm.estimated > 0.0001 {
					bb, eb: [16]u8
					tip(cost_r, fmt.tprintf(tr(loc, .Us_Billed_Mixed), usage_format_cost(bb[:], rm.billed), usage_format_cost(eb[:], rm.estimated)), "", 0, !interactive)
				} else if rm.billed > 0.0001 {
					tip(cost_r, tr(loc, .Us_Billed_Note), "", 0, !interactive)
				} else {
					tip(cost_r, tr(loc, .Us_Api_Prices), "", 0, !interactive)
				}
			}
			draw_text_right(dl, all_unpriced ? "—" : fmt.bprintf(sb[:], "%.1f%%", share), Rect{col_share_x, ry, 52, 28}, 0, 11.5, th.text_muted, .Mono)
			draw_text_right(dl, usage_format_tokens(tb[:], rm.toks), Rect{col_tok_x, ry, 64, 28}, 0, 11.5, th.text_secondary, .Mono)

			ry += 30.0
		}
	}

	return cursor_pointer
}

// Compact 24-hour stacked mini bar sparkline for the sidebar Usage popover!
draw_usage_mini_sparkline :: proc(
	dl: ^Draw_List,
	r: Rect,
	s: ^Usage_Today_Summary,
	th: ^Theme,
) {
	max_v: f64 = 0
	for h in 0 ..< 24 {
		sv: f64 = 0
		for p in Usage_Provider do sv += s.today_hours[h][p].cost_usd
		if sv > max_v do max_v = sv
	}
	gap: f32 = 2.0
	bw := max(2.0, (r.w - gap * 23.0) / 24.0)
	for h in 0 ..< 24 {
		bx := r.x + f32(h) * (bw + gap)
		sv: f64 = 0
		for p in Usage_Provider do sv += s.today_hours[h][p].cost_usd
		if max_v > 0 && sv > 0 {
			tot_h := max(2.5, f32((sv / max_v) * f64(r.h)))
			cur_bot := r.y + r.h
			rem := tot_h
			for p in Usage_Provider {
				pv := s.today_hours[h][p].cost_usd
				if pv <= 0 do continue
				sh := min(rem, max(1.5, f32((pv / sv) * f64(tot_h))))
				draw_rect(dl, Rect{bx, cur_bot - sh, bw, sh}, usage_provider_chart_color(p, th), (rem - sh < 0.5) ? 1.5 : 0.0)
				cur_bot -= sh
				rem -= sh
			}
		} else {
			zc := th.border
			zc[3] *= 0.65
			draw_rect(dl, Rect{bx, r.y + r.h - 2.0, bw, 2.0}, zc, 1.0)
		}
	}
}

// Local midnight of the day containing `ts`, given today's local midnight (DST drift is irrelevant for a day label).
usage_local_day_unix :: proc(ts, today_start: i64) -> i64 {
	d := ts - today_start
	days := d >= 0 ? d / 86400 : -((-d + 86399) / 86400)
	return today_start + days * 86400
}

@(test)
test_usage_30day_hourly_and_model_breakdown :: proc(t: ^testing.T) {
	s: Usage_Today_Summary
	day_start: i64 = 1796169600 // 2026-12-02 00:00:00 UTC
	s.day_start_unix = day_start
	win_start := day_start - i64(USAGE_HISTORY_DAYS - 1) * 86400
	for d in 0 ..< USAGE_HISTORY_DAYS {
		s.days[d] = Usage_Day_Bucket{day_unix = win_start + i64(d) * 86400}
	}

	// Record a Claude turn today at 14:30 and a Codex turn 2 days ago
	usage_record_history(&s, .Claude, "claude-opus-5-5", day_start + 14 * 3600 + 1800, Usage_Bucket{
		input_tokens           = 1000,
		output_tokens          = 500,
		cache_read_tokens      = 50_000,
		cost_usd               = 1.25,
		cache_read_savings_usd = 0.225,
		turns                  = 1,
	})
	usage_record_history(&s, .Codex, "gpt-6.2-codex", day_start - 2 * 86400 + 3600, Usage_Bucket{
		input_tokens      = 2000,
		output_tokens     = 800,
		cache_read_tokens = 10_000,
		cost_usd          = 0.75,
		turns             = 1,
	})

	// Today (24h) aggregates hour 14 only
	v_today := usage_build_agg_view(&s, 0)
	testing.expect(t, v_today.is_hourly, "today view is 24h")
	testing.expect(t, math.abs(v_today.bars[14][.Claude].cost_usd - 1.25) < 0.001, "hour 14 bucket matches")
	testing.expect(t, math.abs(v_today.total.cost_usd - 1.25) < 0.001, "today total excludes 2-days-ago turn")

	// 7-day view combines both turns across 2 active days!
	v_7d := usage_build_agg_view(&s, 1)
	testing.expect_value(t, v_7d.bar_count, 7)
	testing.expect_value(t, v_7d.active_days, 2)
	testing.expect(t, math.abs(v_7d.total.cost_usd - 2.00) < 0.001, "7d total sums Claude + Codex")
	testing.expect_value(t, s.model_count, 2)

	// Date formatting
	dbuf: [24]u8
	testing.expect_value(t, usage_format_day_label(day_start, dbuf[:]), "Dec 2")
}

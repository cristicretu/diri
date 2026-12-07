package diri

import "core:fmt"
import "core:math"
import "core:testing"

// ── Native Metal Usage Graphs & Analytics Dashboard ──────────────────────────
// Inspired by Diri 1.0 (`diri-app/src/usage_page.rs`) + T3 Code analytics:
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
	r: Rect,
	label: string,
	active, hovered: bool,
	th: ^Theme,
) {
	if active {
		draw_rect(dl, r, th.active_fill, r.h * 0.5, th.border_strong, 1.0)
	} else if hovered {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	draw_text_center(dl, label, r, 11.5, active ? th.text : (hovered ? th.text_secondary : th.text_muted), .Regular)
}

// Renders the complete Diri 1.0 / T3 Code Usage Graphs Dashboard inside the Settings right pane!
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

	// ── 1. Top Control Strip: Date Range Subtitle + [Today | 7d | 30d] + [Cost | Tokens] ──
	top_y := pane.y + 72.0
	sub_buf: [160]u8
	sub_str: string
	if !s.scanned {
		sub_str = "Reading local agent transcripts…"
	} else if uv.range_mode == 0 {
		db: [24]u8
		sub_str = fmt.bprintf(sub_buf[:], "Today (%s) · 24h local · This Mac", usage_format_day_label(s.day_start_unix, db[:]))
	} else {
		d0: [24]u8
		d1: [24]u8
		sub_str = fmt.bprintf(
			sub_buf[:],
			"%s — %s · Local · This Mac",
			usage_format_day_label(agg.bar_unix[0], d0[:]),
			usage_format_day_label(agg.bar_unix[max(0, agg.bar_count - 1)], d1[:]),
		)
	}
	if skipped := usage_summary_files_skipped(s); s.scanned && skipped > 0 {
		// The per-provider file budget keeps scans fast; say so instead of dropping history silently.
		full_b: [200]u8
		sub_str = fmt.bprintf(full_b[:], "%s · %d files over scan limit", sub_str, skipped)
		draw_text_ellipsized(dl, sub_str, px, Rect{px, top_y, max(80, pw - 290), 26}, max(80, pw - 290), 11.5, th.text_muted, .Regular)
	} else {
		draw_text_ellipsized(dl, sub_str, px, Rect{px, top_y, max(80, pw - 290), 26}, max(80, pw - 290), 11.5, th.text_muted, .Regular)
	}

	// Right-aligned pill controls: [Today | 7d | 30d]  [Cost | Tokens]
	pill_h: f32 = 24.0
	m_labels := [2]string{"Cost", "Tokens"}
	m_ws := [2]f32{46.0, 56.0}
	r_labels := [3]string{"Today", "7 days", "30 days"}
	r_ws := [3]f32{50.0, 54.0, 60.0}

	mx_right := px + pw
	m_grp_w := m_ws[0] + m_ws[1] + 6.0
	m_grp_r := Rect{mx_right - m_grp_w, top_y + 1.0, m_grp_w, pill_h + 4.0}
	draw_rect(dl, m_grp_r, surface_color(th, 2), m_grp_r.h * 0.5, th.border, 1.0)
	cx_m := m_grp_r.x + 2.0
	for i in 0 ..< 2 {
		rr := Rect{cx_m, m_grp_r.y + 2.0, m_ws[i], pill_h}
		uv.metric_rects[i] = rr
		hov := interactive && rect_contains(rr, mx, my)
		if hov do cursor_pointer = true
		draw_usage_seg_pill(dl, rr, m_labels[i], (i == 1) == uv.show_tokens, hov, th)
		cx_m += m_ws[i] + 2.0
	}

	r_grp_w := r_ws[0] + r_ws[1] + r_ws[2] + 8.0
	r_grp_r := Rect{m_grp_r.x - 10.0 - r_grp_w, top_y + 1.0, r_grp_w, pill_h + 4.0}
	draw_rect(dl, r_grp_r, surface_color(th, 2), r_grp_r.h * 0.5, th.border, 1.0)
	cx_r := r_grp_r.x + 2.0
	for i in 0 ..< 3 {
		rr := Rect{cx_r, r_grp_r.y + 2.0, r_ws[i], pill_h}
		uv.range_rects[i] = rr
		hov := interactive && rect_contains(rr, mx, my)
		if hov do cursor_pointer = true
		draw_usage_seg_pill(dl, rr, r_labels[i], uv.range_mode == i, hov, th)
		cx_r += r_ws[i] + 2.0
	}

	// ── 2. Hero Row: Left Summary + Provider Share Bars | Right Interactive Stacked Bar Chart ──
	hero_y := top_y + 38.0
	hero_h: f32 = 212.0
	left_w := min(f32(226.0), pw * 0.34)
	chart_x := px + left_w + 22.0
	chart_w := max(180.0, (px + pw) - chart_x)

	// Left Hero Stat
	tot_toks := usage_bucket_total_tokens(agg.total)
	hero_lbl := uv.show_tokens ? "Processed tokens" : "Estimated API cost"
	draw_text_ellipsized(dl, hero_lbl, px, Rect{px, hero_y, left_w, 16}, left_w, 12.0, th.text_secondary, .Regular)

	val_buf: [32]u8
	hero_val := uv.show_tokens ? usage_format_tokens(val_buf[:], tot_toks) : usage_format_bucket_cost(val_buf[:], agg.total)
	draw_text_ellipsized(dl, hero_val, px, Rect{px, hero_y + 20, left_w, 36}, left_w, 30.0, th.text, .Medium)
	hero_note_b: [64]u8
	hero_note := "At API list rates, not subscription"
	if agg.total.unpriced_tokens > 0 {
		ub: [20]u8
		hero_note = s.prices_count == 0 ? "No price list yet, cost unknown" : fmt.bprintf(hero_note_b[:], "Excludes %s unpriced tokens", usage_format_tokens(ub[:], agg.total.unpriced_tokens))
	}
	draw_text_ellipsized(dl, hero_note, px, Rect{px, hero_y + 56, left_w, 16}, left_w, 10.5, th.text_muted, .Regular)

	// Provider Share Bars (sorted by active providers first, up to 3 rows cleanly in hero!)
	py := hero_y + 82.0
	shown_p := 0
	for p in Usage_Provider {
		pb := agg.by_provider[p]
		p_toks := usage_bucket_total_tokens(pb)
		if p_toks == 0 && pb.cost_usd < 0.0001 && p != .Claude && p != .Codex do continue
		if shown_p >= 3 do break

		share: f64 = 0
		if uv.show_tokens {
			if tot_toks > 0 do share = clamp(f64(p_toks) / f64(tot_toks), 0.0, 1.0)
		} else {
			if agg.total.cost_usd > 0 do share = clamp(pb.cost_usd / agg.total.cost_usd, 0.0, 1.0)
		}

		pcol := usage_provider_chart_color(p, th)
		lid := usage_provider_logo_id(p)
		if lid >= 0 {
			draw_agent_logo(dl, lid, px + 6.0, py + 8.0, 11.5, pcol)
		} else {
			draw_rect(dl, Rect{px + 2, py + 4, 8, 8}, pcol, 4.0)
		}
		draw_text_ellipsized(dl, usage_provider_name(p), px + 18.0, Rect{px + 18.0, py, left_w - 76, 16}, left_w - 76, 11.5, th.text, .Regular)
		pvb: [24]u8
		pvs := uv.show_tokens ? usage_format_tokens(pvb[:], p_toks) : usage_format_bucket_cost(pvb[:], pb)
		draw_text_right(dl, pvs, Rect{px, py, left_w, 16}, 0.0, 11.5, th.text, .Mono)

		// Track + colored share fill
		tr := Rect{px, py + 20.0, left_w, 4.0}
		draw_rect(dl, tr, th.hover_fill, 2.0)
		if share > 0.004 {
			draw_rect(dl, Rect{tr.x, tr.y, max(4.0, tr.w * f32(share)), tr.h}, pcol, 2.0)
		}

		meta_b: [48]u8
		tb2: [20]u8
		meta_s := fmt.bprintf(meta_b[:], "%.1f%% · %s tokens", share * 100.0, usage_format_tokens(tb2[:], p_toks))
		draw_text_ellipsized(dl, meta_s, px, Rect{px, py + 27.0, left_w, 14}, left_w, 10.0, th.text_muted, .Regular)

		py += 44.0
		shown_p += 1
	}

	// Right Interactive Stacked Bar Chart Card
	card_r := Rect{chart_x, hero_y, chart_w, hero_h}
	draw_rect(dl, card_r, surface_color(th, 2), 12.0, th.border, 1.0)

	// Chart Header ("Daily cost" / "Hourly cost" + Peak readout)
	max_bar_val: f64 = 0
	for i in 0 ..< agg.bar_count {
		sv: f64 = 0
		for p in Usage_Provider {
			sv += usage_bar_value(agg.bars[i][p], uv.show_tokens)
		}
		if sv > max_bar_val do max_bar_val = sv
	}

	ch_title := agg.is_hourly ? (uv.show_tokens ? "Hourly tokens" : "Hourly cost") : (uv.show_tokens ? "Daily tokens" : "Daily cost")
	draw_text_ellipsized(dl, ch_title, card_r.x + 14, Rect{card_r.x + 14, card_r.y + 10, 150, 18}, 150, 12.0, th.text, .Medium)
	pk_b: [24]u8
	pk_lbl_b: [40]u8
	pk_val_s := uv.show_tokens ? usage_format_tokens(pk_b[:], i64(max_bar_val)) : usage_format_cost(pk_b[:], max_bar_val)
	pk_s := fmt.bprintf(pk_lbl_b[:], "Peak %s", pk_val_s)
	draw_text_right(dl, pk_s, Rect{card_r.x + 14, card_r.y + 10, card_r.w - 28, 18}, 0.0, 10.5, th.text_muted, .Mono)

	// Plot area with 3 whisper-soft horizontal gridlines
	plot_r := Rect{card_r.x + 14.0, card_r.y + 36.0, max(60.0, card_r.w - 28.0), 132.0}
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

		// Legend dots on bottom-right of chart card
		leg_y := ax_y + 16.0
		lx := card_r.x + card_r.w - 14.0
		for pi := len(Usage_Provider) - 1; pi >= 0; pi -= 1 {
			p := Usage_Provider(pi)
			if usage_bucket_total_tokens(agg.by_provider[p]) == 0 && p != .Claude && p != .Codex do continue
			nm := usage_provider_name(p)
			nw := measure_text(nm, 10.0, .Regular)
			lx -= nw
			draw_text_ellipsized(dl, nm, lx, Rect{lx, leg_y, nw + 2, 13}, nw + 2, 10.0, th.text_muted, .Regular)
			lx -= 11.0
			draw_rect(dl, Rect{lx, leg_y + 3.0, 7.0, 7.0}, usage_provider_chart_color(p, th), 3.5)
			lx -= 12.0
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

	// ── 3. 5-Column Hairline-Divided KPI Metrics Strip (Diri 1.0 signature!) ──
	kpi_y := hero_y + hero_h + 16.0
	kpi_h: f32 = 66.0
	kpi_r := Rect{px, kpi_y, pw, kpi_h}
	draw_rect(dl, kpi_r, surface_color(th, 2), 10.0, th.border, 1.0)

	all_inp := agg.total.input_tokens + agg.total.cache_read_tokens + agg.total.cache_write_tokens
	cache_pct := (all_inp > 0) ? (f64(agg.total.cache_read_tokens) / f64(all_inp) * 100.0) : 0.0

	k_b0, k_b1, k_b2, k_b3, k_b4: [24]u8
	s_b0, s_b1, s_b2, s_b3, s_b4: [36]u8
	tmp_b0, tmp_b2: [20]u8

	kpis := [5]struct { title, val, sub: string }{
		{
			"Processed tokens",
			usage_format_tokens(k_b0[:], tot_toks),
			fmt.bprintf(s_b0[:], "%s / active day", usage_format_tokens(tmp_b0[:], tot_toks / i64(max(1, agg.active_days)))),
		},
		{
			"Cached input",
			usage_format_tokens(k_b1[:], agg.total.cache_read_tokens),
			fmt.bprintf(s_b1[:], "%.1f%% of input", cache_pct),
		},
		{
			"Uncached input",
			usage_format_tokens(k_b2[:], agg.total.input_tokens),
			fmt.bprintf(s_b2[:], "%s cache writes", usage_format_tokens(tmp_b2[:], agg.total.cache_write_tokens)),
		},
		{
			"Output",
			usage_format_tokens(k_b3[:], agg.total.output_tokens),
			fmt.bprintf(s_b3[:], "%d turns", agg.total.turns),
		},
		{
			"Cache savings",
			usage_format_cost(k_b4[:], agg.total.cache_read_savings_usd),
			fmt.bprintf(s_b4[:], "Est. vs uncached"),
		},
	}

	cell_w := pw / 5.0
	for ki in 0 ..< 5 {
		cx := px + f32(ki) * cell_w
		if ki > 0 {
			draw_rect(dl, Rect{cx, kpi_y + 10.0, 1.0, kpi_h - 20.0}, th.border)
		}
		cw := max(40.0, cell_w - 20.0)
		draw_text_ellipsized(dl, kpis[ki].title, cx + 10.0, Rect{cx + 10.0, kpi_y + 9.0, cw, 14}, cw, 10.5, th.text_muted, .Regular)
		draw_text_ellipsized(dl, kpis[ki].val, cx + 10.0, Rect{cx + 10.0, kpi_y + 25.0, cw, 20}, cw, 15.0, th.text, .Medium)
		draw_text_ellipsized(dl, kpis[ki].sub, cx + 10.0, Rect{cx + 10.0, kpi_y + 46.0, cw, 14}, cw, 10.0, th.text_muted, .Regular)
	}

	// ── 4. Top Models Breakdown Table ──
	tbl_y := kpi_y + kpi_h + 18.0
	draw_text_ellipsized(dl, "Breakdown by model", px, Rect{px, tbl_y, 200, 18}, 200, 12.5, th.text, .Medium)
	{
		src_b: [64]u8
		src_s := "Prices: none cached yet"
		if s.prices_count > 0 && s.prices_updated_unix > 0 {
			db: [24]u8
			src_s = fmt.bprintf(src_b[:], "Prices: LiteLLM, %s", usage_format_day_label(usage_local_day_unix(s.prices_updated_unix, s.day_start_unix), db[:]))
		}
		draw_text_right(dl, src_s, Rect{px + 200, tbl_y, pw - 200, 18}, 0, 10.5, th.text_muted, .Regular)
	}

	// Aggregate & sort top models for the selected range
	Model_Agg :: struct {
		idx:      int,
		cost:     f64,
		toks:     i64,
		unpriced: i64,
	}
	ranked: [USAGE_MAX_MODELS]Model_Agg
	r_cnt := 0
	start_d := (uv.range_mode == 0) ? (USAGE_HISTORY_DAYS - 1) : ((uv.range_mode == 1) ? (USAGE_HISTORY_DAYS - 7) : 0)
	for mi in 0 ..< s.model_count {
		mc: f64 = 0
		mt: i64 = 0
		mu: i64 = 0
		for d in start_d ..< USAGE_HISTORY_DAYS {
			mc += s.models[mi].days_cost[d]
			mt += s.models[mi].days_toks[d]
			mu += s.models[mi].days_unpriced_toks[d]
		}
		if mt <= 0 && mc <= 0.0001 do continue
		ranked[r_cnt] = Model_Agg{idx = mi, cost = mc, toks = mt, unpriced = mu}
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

	hdr_y := tbl_y + 24.0
	col_cost_x := px + pw - 210.0
	col_share_x := px + pw - 130.0
	col_tok_x := px + pw - 64.0
	draw_text_ellipsized(dl, "Model", px, Rect{px, hdr_y, 220, 16}, 220, 10.5, th.text_muted, .Regular)
	draw_text_right(dl, "Cost", Rect{col_cost_x, hdr_y, 64, 16}, 0, 10.5, th.text_muted, .Regular)
	draw_text_right(dl, "Share", Rect{col_share_x, hdr_y, 52, 16}, 0, 10.5, th.text_muted, .Regular)
	draw_text_right(dl, "Tokens", Rect{col_tok_x, hdr_y, 64, 16}, 0, 10.5, th.text_muted, .Regular)
	draw_rect(dl, Rect{px, hdr_y + 20.0, pw, 1.0}, th.border)

	ry := hdr_y + 24.0
	max_rows := min(r_cnt, max(1, int((pane.y + pane.h - ry - 12.0) / 30.0)))
	if r_cnt == 0 {
		draw_text_ellipsized(dl, "No usage recorded in this period yet.", px, Rect{px, ry + 6.0, pw, 18}, pw, 12.0, th.text_muted, .Regular)
	} else {
		for ri in 0 ..< min(r_cnt, max_rows) {
			rm := ranked[ri]
			mrow := &s.models[rm.idx]
			pcol := usage_provider_chart_color(mrow.provider, th)
			lid := usage_provider_logo_id(mrow.provider)
			if lid >= 0 {
				draw_agent_logo(dl, lid, px + 8.0, ry + 14.0, 12.0, pcol)
			}
			mname := string(mrow.name_buf[:mrow.name_len])
			draw_text_ellipsized(dl, mname, px + 22.0, Rect{px + 22.0, ry, max(60, col_cost_x - px - 28), 28}, max(60, col_cost_x - px - 28), 12.0, th.text, .Regular)

			cb: [20]u8
			sb: [16]u8
			tb: [20]u8
			share := (agg.total.cost_usd > 0) ? clamp(rm.cost / agg.total.cost_usd * 100.0, 0.0, 100.0) : 0.0
			// A model with no LiteLLM price shows its tokens but "—" for cost and share.
			m_bucket := Usage_Bucket{cost_usd = rm.cost, unpriced_tokens = rm.unpriced}
			all_unpriced := rm.unpriced > 0 && rm.cost <= 0
			draw_text_right(dl, usage_format_bucket_cost(cb[:], m_bucket), Rect{col_cost_x, ry, 64, 28}, 0, 11.5, all_unpriced ? th.text_muted : th.text_secondary, .Mono)
			draw_text_right(dl, all_unpriced ? "—" : fmt.bprintf(sb[:], "%.1f%%", share), Rect{col_share_x, ry, 52, 28}, 0, 11.5, th.text_muted, .Mono)
			draw_text_right(dl, usage_format_tokens(tb[:], rm.toks), Rect{col_tok_x, ry, 64, 28}, 0, 11.5, th.text_secondary, .Mono)

			if ri < min(r_cnt, max_rows) - 1 {
				rc := th.border
				rc[3] *= 0.6
				draw_rect(dl, Rect{px, ry + 29.0, pw, 1.0}, rc)
			}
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
	draw_rect(dl, r, surface_color(th, 2), 8.0, th.border, 1.0)
	inner := Rect{r.x + 8.0, r.y + 6.0, max(20.0, r.w - 16.0), max(10.0, r.h - 12.0)}

	max_v: f64 = 0
	for h in 0 ..< 24 {
		sv: f64 = 0
		for p in Usage_Provider do sv += s.today_hours[h][p].cost_usd
		if sv > max_v do max_v = sv
	}
	gap: f32 = 2.0
	bw := max(2.0, (inner.w - gap * 23.0) / 24.0)
	for h in 0 ..< 24 {
		bx := inner.x + f32(h) * (bw + gap)
		sv: f64 = 0
		for p in Usage_Provider do sv += s.today_hours[h][p].cost_usd
		if max_v > 0 && sv > 0 {
			tot_h := max(2.5, f32((sv / max_v) * f64(inner.h)))
			cur_bot := inner.y + inner.h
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
			draw_rect(dl, Rect{bx, inner.y + inner.h - 2.0, bw, 2.0}, zc, 1.0)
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

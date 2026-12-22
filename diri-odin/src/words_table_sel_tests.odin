package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

TABLE_SEL_PNG_OUT :: #config(TABLE_SEL_PNG_OUT, "")

@(private = "file")
TABLE_SEL_DOC :: "Intro line above table.\n\n| System | How it gets speed | Measured speed | Biggest weakness |\n|---|---|---|---|\n| alpha-row | First row details with enough words to wrap onto two lines easily. | Fast 10ms latency with low overhead. | Needs extra tuning when screens change fast. |\n| diri-cua | OS-level AX + `cua_find` + `cua_act` + `cua_run_task` + ScreenCaptureKit + local split. | 1-30 ms AX observe, 72 ms click, 80-150 ms batch, 0 focus steals. | The brain is still turn-based MCP. Every step still waits 1-5s and `cua_act` only runs synchronously with no live pixels. |\n\nOutro line below table."

@(private = "file")
TABLE_SEL_LIST_DOC :: "| Area | Notes |\n|---|---|\n| Sidebar | <ul><li>Keep row icons aligned</li><li>Show hover state cleanly</li></ul> |\n| Table | First line<br>Second line in the same cell |"

@(private = "file")
TABLE_SEL_RTL_DOC :: "| النظام | التفاصيل | الملاحظات |\n|---|---|---|\n| الأول | سطر أول طويل بما يكفي ليلتف على عدة أسطر داخل الخلية نفسها. | ملاحظة قصيرة |\n| البند | هذا وصف طويل جدا للخلية الثانية يمتد عبر عدة أسطر متتالية للتحقق من أن التحديد داخل خلية واحدة لا يمتد إلى بقية الصف أبدا. | ملاحظة أخرى في نفس الصف |"

@(private = "file")
table_sel_render :: proc(
	wi: ^Words_Interact,
	doc: string,
	sel: ^Words_Selection,
	scroll_off: f32 = 0,
	wide: Words_Wide = Words_Wide{0, 1400},
) -> (sel_quads: [dynamic]Quad) {
	th := theme_dark()
	sm := size_metrics(.Default)
	quads := make([]Quad, 20000, context.temp_allocator)
	vp := Rect{0, 0, 1400, 1200}
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = vp}
	words_interact_reset(wi, scroll_off, vp)
	_ = words_layout_or_draw_whole(&dl, doc, false, 60, 40 - scroll_off, 900, sm, &th, false, "Copy", "Copied", -1, -1, true, wi, sel, true, nil, wide)
	sc := theme_tok(&th, .Selection)
	for q in dl.quads[:dl.count] {
		if q.kind == 0 && q.w > 0 && q.h > 0 &&
		   abs(q.r - sc[0]) < 0.01 && abs(q.g - sc[1]) < 0.01 &&
		   abs(q.b - sc[2]) < 0.01 && abs(q.a - sc[3]) < 0.01 {
			append(&sel_quads, q)
		}
	}
	return sel_quads
}

// Finds the exact cell box and visual bounds for the run containing `needle`.
@(private = "file")
table_find_cell :: proc(t: ^testing.T, wi: ^Words_Interact, needle: string) -> (cell: Words_Cell_Box, vis_x0, vis_x1: f32, rtl: bool) {
	found := false
	for r in wi.runs[:wi.run_count] {
		if r.cell.y1 > r.cell.y0 && strings.contains(r.text, needle) {
			cell = r.cell
			rtl = r.cell_rtl
			found = true
			break
		}
	}
	testing.expectf(t, found, "cell containing %q found", needle)
	if !found do return {}, 0, 0, false
	vis_x0, vis_x1 = 1e9, -1e9
	for r in wi.runs[:wi.run_count] {
		if r.cell == cell {
			vis_x0 = min(vis_x0, r.r.x)
			vis_x1 = max(vis_x1, r.r.x + r.r.w)
		}
	}
	// Actual column bounds (finite for inner columns, tight around runs for outer columns).
	if cell.x0 > -1e8 do vis_x0 = cell.x0
	else do vis_x0 -= 12.0
	if cell.x1 < 1e8 do vis_x1 = cell.x1
	else do vis_x1 += 12.0
	return cell, vis_x0, vis_x1, rtl
}

@(test)
test_words_table_single_cell_selection_stays_in_cell :: proc(t: ^testing.T) {
	wi0 := new(Words_Interact)
	defer free(wi0)
	wi1 := new(Words_Interact)
	defer free(wi1)

	sq0 := table_sel_render(wi0, TABLE_SEL_DOC, nil)
	delete(sq0)

	needles := [4]string{"diri-cua", "OS-level", "observe", "turn-based"}
	for col in 0 ..< 4 {
		cell, cx0, cx1, _ := table_find_cell(t, wi0, needles[col])
		cy0, cy1 := cell.y0, cell.y1

		sel_fwd := Words_Selection{
			active = true,
			ax     = cx0 + 14.0,
			ay     = cy0 + 12.0,
			fx     = cx1 - 14.0,
			fy     = cy1 - 10.0,
		}
		sq_fwd := table_sel_render(wi1, TABLE_SEL_DOC, &sel_fwd)
		defer delete(sq_fwd)
		testing.expectf(t, len(sq_fwd) > 0, "col %d should produce selection highlight quads", col)
		for q in sq_fwd {
			testing.expectf(t, q.x >= cx0 - 1.0 && q.x + q.w <= cx1 + 1.0,
				"col %d highlight [%.1f, %.1f] leaked outside cell [%.1f, %.1f]", col, q.x, q.x + q.w, cx0, cx1)
			testing.expectf(t, q.y >= cy0 - 1.0 && q.y + q.h <= cy1 + 1.0,
				"col %d highlight y leaked outside row", col)
		}

		txt_fwd := words_extract_selected_text(wi1, &sel_fwd, context.temp_allocator)
		testing.expectf(t, len(txt_fwd) > 0, "col %d extracted text should not be empty", col)
		testing.expectf(t, !strings.contains(txt_fwd, "\t"), "col %d single-cell selection should not contain tabs: %q", col, txt_fwd)
		switch col {
		case 0:
			testing.expect(t, strings.contains(txt_fwd, "diri-cua"), "col 0 text present")
			testing.expect(t, !strings.contains(txt_fwd, "ScreenCaptureKit"), "col 0 must not include col 1")
			testing.expect(t, !strings.contains(txt_fwd, "turn-based"), "col 0 must not include col 3")
		case 1:
			testing.expect(t, strings.contains(txt_fwd, "OS-level"), "col 1 text present")
			testing.expect(t, !strings.contains(txt_fwd, "diri-cua"), "col 1 must not include col 0")
			testing.expect(t, !strings.contains(txt_fwd, "observe"), "col 1 must not include col 2")
			testing.expect(t, !strings.contains(txt_fwd, "turn-based"), "col 1 must not include col 3")
		case 2:
			testing.expect(t, strings.contains(txt_fwd, "observe"), "col 2 text present")
			testing.expect(t, !strings.contains(txt_fwd, "ScreenCaptureKit"), "col 2 must not include col 1")
			testing.expect(t, !strings.contains(txt_fwd, "turn-based"), "col 2 must not include col 3")
		case 3:
			testing.expect(t, strings.contains(txt_fwd, "turn-based"), "col 3 text present")
			testing.expect(t, strings.contains(txt_fwd, "synchronously"), "col 3 later wrapped line present")
			testing.expect(t, !strings.contains(txt_fwd, "diri-cua"), "col 3 must not include col 0")
			testing.expect(t, !strings.contains(txt_fwd, "ScreenCaptureKit"), "col 3 must not include col 1")
			testing.expect(t, !strings.contains(txt_fwd, "focus steals"), "col 3 must not include col 2")
		}

		// Reverse drag (bottom-right to top-left) inside the same cell must produce identical confinement.
		sel_rev := Words_Selection{
			active = true,
			ax     = cx1 - 14.0,
			ay     = cy1 - 10.0,
			fx     = cx0 + 14.0,
			fy     = cy0 + 12.0,
		}
		sq_rev := table_sel_render(wi1, TABLE_SEL_DOC, &sel_rev)
		defer delete(sq_rev)
		for q in sq_rev {
			testing.expectf(t, q.x >= cx0 - 1.0 && q.x + q.w <= cx1 + 1.0,
				"col %d reverse drag leaked outside cell", col)
		}
		txt_rev := words_extract_selected_text(wi1, &sel_rev, context.temp_allocator)
		testing.expect_value(t, txt_rev, txt_fwd)
	}
}

@(test)
test_words_table_multi_cell_and_triple_click :: proc(t: ^testing.T) {
	wi0 := new(Words_Interact)
	defer free(wi0)
	wi1 := new(Words_Interact)
	defer free(wi1)

	sq0 := table_sel_render(wi0, TABLE_SEL_DOC, nil, scroll_off = 20.0)
	delete(sq0)

	c1, c1x0, c1x1, _ := table_find_cell(t, wi0, "OS-level")
	_, _, c2x1, _ := table_find_cell(t, wi0, "observe")
	r2y0, r2y1 := c1.y0, c1.y1

	// 1. Diagonal cross-cell drag within row 2: col 1 line 2 -> col 2 line 1.
	sel_diag := Words_Selection{
		active = true,
		ax     = c1x0 + 16.0,
		ay     = r2y0 + 36.0,
		fx     = c2x1 - 16.0,
		fy     = r2y0 + 14.0,
	}
	sq_diag := table_sel_render(wi1, TABLE_SEL_DOC, &sel_diag, scroll_off = 20.0)
	defer delete(sq_diag)
	testing.expect(t, len(sq_diag) > 0, "cross-cell drag highlights cells")
	for q in sq_diag {
		testing.expectf(t, q.x >= c1x0 - 1.0 && q.x + q.w <= c2x1 + 1.0,
			"col 1->2 highlight [%.1f, %.1f] leaked outside [%.1f, %.1f]", q.x, q.x + q.w, c1x0, c2x1)
	}
	txt_diag := words_extract_selected_text(wi1, &sel_diag, context.temp_allocator)
	testing.expectf(t, strings.contains(txt_diag, "\t"), "cells in same row joined by tab, got %q", txt_diag)
	testing.expect(t, !strings.contains(txt_diag, "diri-cua"), "col 0 excluded")
	testing.expect(t, !strings.contains(txt_diag, "turn-based"), "col 3 excluded")

	// 2. Cross-row drag: row 1 col 3 -> row 2 col 1.
	r1c3, r1c3x0, _, _ := table_find_cell(t, wi0, "tuning")
	sel_rows := Words_Selection{
		active = true,
		ax     = r1c3x0 + 14.0,
		ay     = r1c3.y0 + 12.0,
		fx     = c1x1 - 14.0,
		fy     = r2y1 - 10.0,
	}
	sq_rows := table_sel_render(wi1, TABLE_SEL_DOC, &sel_rows, scroll_off = 20.0)
	defer delete(sq_rows)
	testing.expect(t, len(sq_rows) > 0, "cross-row drag highlights cells")
	txt_rows := words_extract_selected_text(wi1, &sel_rows, context.temp_allocator)
	testing.expect(t, strings.contains(txt_rows, "tuning"), "row 1 col 3 included")
	testing.expect(t, strings.contains(txt_rows, "diri-cua\t"), "row 2 col 0 + tab included")
	testing.expect(t, strings.contains(txt_rows, "OS-level"), "row 2 col 1 included")
	testing.expect(t, !strings.contains(txt_rows, "alpha-row"), "row 1 col 0 excluded")
	testing.expect(t, !strings.contains(txt_rows, "turn-based"), "row 2 col 3 excluded")

	// 3. Prose above -> table cell (row 1 col 0).
	r1c0, _, r1c0x1, _ := table_find_cell(t, wi0, "alpha-row")
	sel_above := Words_Selection{
		active = true,
		ax     = 60.0,
		ay     = 45.0,
		fx     = r1c0x1 - 10.0,
		fy     = r1c0.y0 + 18.0,
	}
	sq_above := table_sel_render(wi1, TABLE_SEL_DOC, &sel_above, scroll_off = 20.0)
	defer delete(sq_above)
	txt_above := words_extract_selected_text(wi1, &sel_above, context.temp_allocator)
	testing.expect(t, strings.contains(txt_above, "Intro line"), "intro prose included")
	testing.expect(t, strings.contains(txt_above, "Biggest weakness"), "header row included")
	testing.expect(t, strings.contains(txt_above, "alpha-row"), "row 1 col 0 included")
	testing.expect(t, !strings.contains(txt_above, "First row details"), "row 1 col 1 excluded")

	// 4. Triple-click inside row 2 col 3 selects ONLY that cell, never the full row!
	_, c3x0_r2, c3x1_r2, _ := table_find_cell(t, wi0, "turn-based")
	sel_tc: Words_Selection
	ok := words_select_line_at(wi0, &sel_tc, c3x0_r2 + 24.0, (r2y0 + 18.0) - wi0.scroll_off)
	testing.expect(t, ok, "triple-click inside cell succeeds")
	sq_tc := table_sel_render(wi1, TABLE_SEL_DOC, &sel_tc, scroll_off = 20.0)
	defer delete(sq_tc)
	testing.expect(t, len(sq_tc) > 0, "triple-click highlights cell")
	for q in sq_tc {
		testing.expectf(t, q.x >= c3x0_r2 - 1.0 && q.x + q.w <= c3x1_r2 + 1.0,
			"triple-click highlight [%.1f, %.1f] leaked outside col 3 [%.1f, %.1f]", q.x, q.x + q.w, c3x0_r2, c3x1_r2)
	}
	txt_tc := words_extract_selected_text(wi1, &sel_tc, context.temp_allocator)
	testing.expectf(t, strings.contains(txt_tc, "The brain") && strings.contains(txt_tc, "turn-based"), "triple-click gets start of cell, got %q", txt_tc)
	testing.expectf(t, strings.contains(txt_tc, "pixels."), "triple-click gets end of cell, got %q", txt_tc)
	testing.expect(t, !strings.contains(txt_tc, "diri-cua"), "triple-click excludes col 0")
	testing.expect(t, !strings.contains(txt_tc, "ScreenCaptureKit"), "triple-click excludes col 1")
	testing.expect(t, !strings.contains(txt_tc, "focus steals"), "triple-click excludes col 2")
}

@(test)
test_words_table_list_and_rtl_cell_selection :: proc(t: ^testing.T) {
	wi0 := new(Words_Interact)
	defer free(wi0)
	wi1 := new(Words_Interact)
	defer free(wi1)

	// 1. Cell with <ul><li> items: multi-line drag stays inside the Notes cell, excludes Area column.
	sq0 := table_sel_render(wi0, TABLE_SEL_LIST_DOC, nil)
	delete(sq0)
	cell_l, lx0, lx1, _ := table_find_cell(t, wi0, "aligned")
	sel_l := Words_Selection{active = true, ax = lx0 + 16.0, ay = cell_l.y0 + 10.0, fx = lx1 - 10.0, fy = cell_l.y1 - 8.0}
	sq_l := table_sel_render(wi1, TABLE_SEL_LIST_DOC, &sel_l)
	defer delete(sq_l)
	for q in sq_l {
		testing.expectf(t, q.x >= lx0 - 1.0 && q.x + q.w <= lx1 + 1.0, "list cell highlight leaked outside cell")
	}
	txt_l := words_extract_selected_text(wi1, &sel_l, context.temp_allocator)
	testing.expect(t, strings.contains(txt_l, "aligned") && strings.contains(txt_l, "hover"), "both list items selected")
	testing.expect(t, !strings.contains(txt_l, "Sidebar"), "left column excluded")

	// 2. RTL table: multi-line drag inside the description cell stays inside that cell.
	sq_r0 := table_sel_render(wi0, TABLE_SEL_RTL_DOC, nil)
	delete(sq_r0)
	cell_r, rx0, rx1, cell_r_rtl := table_find_cell(t, wi0, "للتحقق")
	testing.expect(t, cell_r_rtl, "RTL table detected")
	sel_r := Words_Selection{active = true, ax = rx1 - 14.0, ay = cell_r.y0 + 10.0, fx = rx0 + 14.0, fy = cell_r.y1 - 8.0}
	sq_r := table_sel_render(wi1, TABLE_SEL_RTL_DOC, &sel_r)
	defer delete(sq_r)
	testing.expect(t, len(sq_r) > 0, "RTL cell highlights")
	for q in sq_r {
		testing.expectf(t, q.x >= rx0 - 1.0 && q.x + q.w <= rx1 + 1.0, "RTL cell highlight leaked outside cell")
	}
	txt_r := words_extract_selected_text(wi1, &sel_r, context.temp_allocator)
	testing.expect(t, strings.contains(txt_r, "للتحقق"), "RTL cell text present")
	testing.expect(t, !strings.contains(txt_r, "البند"), "RTL col 0 excluded")
	testing.expect(t, !strings.contains(txt_r, "ملاحظة"), "RTL col 2 excluded")
}

@(test)
test_words_table_selection_png :: proc(t: ^testing.T) {
	when TABLE_SEL_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	W, H :: f32(1240), f32(340)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	_ = os.make_directory_all(TABLE_SEL_PNG_OUT)
	frames_dir := fmt.tprintf("%s/drag-frames", TABLE_SEL_PNG_OUT)
	_ = os.make_directory_all(frames_dir)

	sm := size_metrics(.Default)
	wi := new(Words_Interact)
	defer free(wi)

	render_case :: proc(t: ^testing.T, wi: ^Words_Interact, th: ^Theme, sm: Size_Metrics, sel: ^Words_Selection, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		vp := Rect{0, 0, W, H}
		dl := Draw_List{quads = quads, cap = qcap, clip = vp}
		draw_rect(&dl, vp, th.surfaces[0], 0)
		words_interact_reset(wi, 0, vp)
		_ = words_layout_or_draw_whole(&dl, TABLE_SEL_DOC, false, 36, 20, 900, sm, th, false, "Copy", "Copied", -1, -1, true, wi, sel, true, nil, Words_Wide{0, W - 36})
		bg := th.surfaces[0]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}

	th_dark := theme_dark()
	th_light := theme_light()

	// Measure geometry.
	render_case(t, wi, &th_dark, sm, nil, fmt.tprintf("%s/00-base.png", TABLE_SEL_PNG_OUT))
	c3, c3x0, c3x1, _ := table_find_cell(t, wi, "turn-based")
	c1, c1x0, _, _ := table_find_cell(t, wi, "OS-level")
	_, _, c2x1, _ := table_find_cell(t, wi, "observe")
	r2y0, r2y1 := c3.y0, c3.y1

	sel_cell := Words_Selection{active = true, ax = c3x0 + 14.0, ay = r2y0 + 12.0, fx = c3x1 - 36.0, fy = r2y1 - 12.0}
	render_case(t, wi, &th_dark, sm, &sel_cell, fmt.tprintf("%s/single-cell-dark.png", TABLE_SEL_PNG_OUT))
	render_case(t, wi, &th_light, sm, &sel_cell, fmt.tprintf("%s/single-cell-light.png", TABLE_SEL_PNG_OUT))

	sel_two := Words_Selection{active = true, ax = c1x0 + 16.0, ay = r2y0 + 34.0, fx = c2x1 - 20.0, fy = r2y0 + 14.0}
	render_case(t, wi, &th_dark, sm, &sel_two, fmt.tprintf("%s/two-cells-dark.png", TABLE_SEL_PNG_OUT))

	sel_tc: Words_Selection
	_ = words_select_line_at(wi, &sel_tc, c3x0 + 24.0, r2y0 + 18.0)
	render_case(t, wi, &th_dark, sm, &sel_tc, fmt.tprintf("%s/triple-click-dark.png", TABLE_SEL_PNG_OUT))

	// 30-frame drag animation across all 3 lines of row 2 col 3 (4 rest frames + 26 drag frames).
	ax, ay := c3x0 + 14.0, r2y0 + 14.0
	for fi in 0 ..< 30 {
		p := fmt.tprintf("%s/%04d.png", frames_dir, fi)
		if fi < 4 {
			render_case(t, wi, &th_dark, sm, nil, p)
			continue
		}
		u := f32(fi - 3) / 26.0
		// Move across line 1 (0..0.33), line 2 (0.33..0.66), line 3 (0.66..1.0).
		seg := min(2, int(u * 3.0))
		su := clamp(u * 3.0 - f32(seg), 0.0, 1.0)
		fx := c3x0 + 18.0 + su * (c3x1 - c3x0 - 44.0)
		fy := r2y0 + 14.0 + f32(seg) * 19.0
		s := Words_Selection{active = true, ax = ax, ay = ay, fx = fx, fy = fy}
		render_case(t, wi, &th_dark, sm, &s, p)
	}
	_ = c1
}

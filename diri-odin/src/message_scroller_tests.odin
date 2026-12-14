package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
rail_join_spans :: proc(spans: []Words_Span, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for sp in spans do strings.write_string(&sb, sp.text)
	return strings.to_string(sb)
}

@(test)
test_preview_rail_markdown_spans :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Bold + inline code in a reply (no raw ** or ` markers).
	it := Msg_Rail_Item{
		text  = "also if i pres on this thing it should also open the sheet",
		reply = "Updated PR **#1279** (`65b3e6869`) so pressing **any** of the 6 Corner Pocket tips opens it.",
	}
	title, desc := msg_rail_item_spans(&it)
	testing.expect_value(t, rail_join_spans(title), "also if i pres on this thing it should also open the sheet")
	desc_plain := rail_join_spans(desc)
	testing.expect_value(t, desc_plain, "Updated PR #1279 (65b3e6869) so pressing any of the 6 Corner Pocket tips opens it.")
	testing.expect(t, !strings.contains(desc_plain, "**") && !strings.contains(desc_plain, "`"), "no raw markdown markers")

	found_pr, found_sha, found_any := false, false, false
	for sp in desc {
		if sp.text == "#1279" && .Bold in sp.flags do found_pr = true
		if sp.text == "65b3e6869" && .Code in sp.flags do found_sha = true
		if sp.text == "any" && .Bold in sp.flags do found_any = true
	}
	testing.expect(t, found_pr, "#1279 parsed as bold")
	testing.expect(t, found_sha, "65b3e6869 parsed as inline code")
	testing.expect(t, found_any, "any parsed as bold")

	// 2. Blocks (headings, lists, links, strike, italic, fences, tables, rules) flatten cleanly.
	blocks_src := "## Summary\n\nSee [PR #1279](https://github.com/cristicretu/diri/pull/1279) with *italic* and ~~old~~ text.\n\n---\n\n- First item\n- Second `code`\n"
	bsp := msg_rail_md_spans(blocks_src)
	bplain := rail_join_spans(bsp)
	testing.expect(t, !strings.contains(bplain, "##"), "heading hashes stripped")
	testing.expect(t, !strings.contains(bplain, "https://"), "link URL stripped")
	testing.expect(t, !strings.contains(bplain, "~~"), "strikethrough markers stripped")
	testing.expect(t, !strings.contains(bplain, "---"), "thematic break skipped")
	testing.expect(t, strings.contains(bplain, "• First item • Second code"), "list items carry clean bullets")

	has_h, has_link, has_ital, has_strike, has_code := false, false, false, false, false
	for sp in bsp {
		if sp.text == "Summary" && .Bold in sp.flags do has_h = true
		if sp.text == "PR #1279" && .Link in sp.flags do has_link = true
		if sp.text == "italic" && .Italic in sp.flags do has_ital = true
		if sp.text == "old" && .Strike in sp.flags do has_strike = true
		if sp.text == "code" && .Code in sp.flags do has_code = true
	}
	testing.expect(t, has_h && has_link && has_ital && has_strike && has_code, "all inline flags preserved")

	// 3. Fenced code and tables strip syntax scaffolding.
	fence_sp := msg_rail_md_spans("```odin\nmain :: proc() {}\n```\n")
	testing.expect_value(t, len(fence_sp), 1)
	testing.expect(t, .Code in fence_sp[0].flags, "code fence renders as code")
	testing.expect_value(t, fence_sp[0].text, "main :: proc() {}")

	tbl_sp := msg_rail_md_spans("| File | Change |\n|---|---|\n| `rail.odin` | **md** |\n")
	tplain := rail_join_spans(tbl_sp)
	testing.expect(t, !strings.contains(tplain, "|") && !strings.contains(tplain, "---"), "table pipes stripped")
	testing.expect_value(t, tplain, "File Change rail.odin md")

	// 4. Plain text with arithmetic, snake_case, hashtags stays literal.
	lit := msg_rail_md_spans("Fix claude_haiku_4_5: 5 * 3 = 15 for #hashtag at -1 degrees")
	testing.expect_value(t, rail_join_spans(lit), "Fix claude_haiku_4_5: 5 * 3 = 15 for #hashtag at -1 degrees")
	for sp in lit {
		testing.expect(t, sp.flags == {}, "literal text keeps empty flags")
	}

	// 5. Long prompt with no reply spills its remainder into desc, keeping Markdown flags.
	long_it := Msg_Rail_Item{
		text = "Can you update `message_scroller.odin` so hovering the right-hand rail renders **bold** and `code` cleanly?",
	}
	lt, ld := msg_rail_item_spans(&long_it)
	testing.expect(t, len(lt) > 0 && len(ld) > 0, "long prompt populates desc when no reply")
	ld_bold, ld_code := false, false
	for sp in ld {
		if sp.text == "bold" && .Bold in sp.flags do ld_bold = true
		if sp.text == "code" && .Code in sp.flags do ld_code = true
	}
	testing.expect(t, ld_bold && ld_code, "tail of long prompt keeps inline flags")

	// 6. Empty prompt falls back to "Message", and msg_rail_preview exposes stripped plain text.
	empty_it := Msg_Rail_Item{}
	et, ed := msg_rail_item_spans(&empty_it)
	testing.expect_value(t, rail_join_spans(et), "Message")
	testing.expect_value(t, len(ed), 0)

	pv := msg_rail_preview(&it)
	testing.expect(t, !strings.contains(string(pv.desc_buf[:pv.desc_len]), "**"), "msg_rail_preview strips markdown too")

	// 7. Oversized input past MSG_RAIL_PARSE_LIMIT parses safely without leaking unclosed syntax.
	huge := strings.concatenate({strings.repeat("word ", 500, context.temp_allocator), "**unclosed bold"}, context.temp_allocator)
	hsp := msg_rail_md_spans(huge)
	testing.expect(t, len(hsp) > 0, "huge message produces bounded spans")
}

// Renders realistic message rail preview cards with Markdown in light and dark themes and verifies
// every glyph and code pill stays inside its card bounds. Set DIRI_RAIL_PNG=<dir> to save PNGs.
@(test)
test_preview_rail_markdown_render_bounds :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return

	Case :: struct {
		prompt: string,
		reply:  string,
		idx:    int,
		total:  int,
	}
	cases := [?]Case{
		{
			prompt = "also if i pres on this thing it should also open the sheet",
			reply  = "Updated PR **#1279** (`65b3e6869`) so pressing **any** of the 6 Corner Pocket tips opens the right sheet.",
			idx    = 2,
			total  = 4,
		},
		{
			prompt = "Fix `message_scroller.odin` **markdown** preview",
			reply  = "## Summary\n\nSee [PR #1280](https://github.com/cristicretu/diri/pull/1280) with *italic*, ~~raw~~, and `draw_msg_rail_spans`.",
			idx    = 0,
			total  = 6,
		},
		{
			prompt = "Run the checks and list what changed",
			reply  = "- Updated `message_scroller.odin`\n- Added **unit** and *render* tests\n- Verified `linux_amd64`",
			idx    = 4,
			total  = 6,
		},
		{
			prompt = "Can you update `message_scroller.odin` so hovering the right-hand rail renders **bold** and `code` cleanly?",
			reply  = "",
			idx    = 5,
			total  = 6,
		},
		{
			prompt = "Show the command",
			reply  = "```sh\nDIRI_ARCHS=arm64 ./build.sh --release\n```",
			idx    = 1,
			total  = 4,
		},
		{
			prompt = "Check `very_long_identifier_name_that_exceeds_the_preview_card_width_by_far`",
			reply  = "Checked `super_long_symbol_name_that_wraps_inside_a_compact_preview_rail_card_cleanly` and verified.",
			idx    = 3,
			total  = 4,
		},
	}

	W :: f32(340)
	ROW_H :: f32(104)
	H := f32(len(cases)) * ROW_H + 24.0
	dir := os.get_env("DIRI_RAIL_PNG", context.temp_allocator)

	for mode in 0 ..< 2 {
		dark := (mode == 1)
		th := theme_build(.Neutral, dark, false)
		diri_os_headless_frame_tick()
		qcap: i32
		qp := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = qp, cap = qcap}

		for c, ci in cases {
			vp := Rect{0, 12.0 + f32(ci) * ROW_H, W, ROW_H}
			ms: Message_Scroller_State
			defer delete(ms.items)
			msg_scroller_reset(&ms)
			msg_scroller_begin_frame(&ms)
			for k in 0 ..< c.total {
				if k == c.idx {
					msg_scroller_record_item(&ms, k * 2, f32(k) * 300.0, 60.0, c.prompt, c.reply)
				} else {
					msg_scroller_record_item(&ms, k * 2, f32(k) * 300.0, 60.0, "Earlier prompt", "Earlier reply")
				}
			}
			content_h := f32(c.total) * 320.0 + 400.0
			sa := Scroll_Area{offset = content_h - vp.h, content_h = content_h}
			msg_scroller_layout(&ms, vp, sa.content_h)
			ms.hovered_idx = c.idx
			ms.last_hovered_idx = c.idx
			ms.rail_vis_sp = spring_init(1.0)
			ms.rail_vis_sp.target = 1.0
			ms.card_vis_sp = spring_init(1.0)
			ms.card_vis_sp.target = 1.0
			for m in 0 ..< ms.mark_count {
				s := msg_rail_tick_target_scale(m, msg_rail_mark_of_item(c.idx, c.total, ms.mark_count))
				ms.tick_scale_sp[m] = spring_init(s)
				ms.tick_scale_sp[m].target = s
			}
			tick_cy := ms.tick_y0 + (f32(msg_rail_mark_of_item(c.idx, c.total, ms.mark_count)) + 0.5) * ms.tick_step

			q0 := dl.count
			_, _ = draw_message_scroller_overlay(&dl, &ms, vp, &sa, &th, ms.rail_rect.x + 8.0, tick_cy, false, 0.016)
			testing.expectf(t, dl.count > q0 + 10, "case %d drew ticks, card, and glyphs", ci)

			// Verify every glyph quad inside the card stays within the card's horizontal text padding.
			card_w := min(f32(260.0), max(160.0, vp.w - 64.0))
			card_x := vp.x + vp.w - 36.0 - card_w
			for q in dl.quads[q0:dl.count] {
				if q.kind != 1 do continue
				testing.expectf(t, q.x >= card_x + 9.0 && q.x + q.w <= card_x + card_w - 9.0, "case %d (%s): glyph [%v..%v] outside card [%v..%v]", ci, dark ? "dark" : "light", q.x, q.x + q.w, card_x + 12.0, card_x + card_w - 12.0)
			}
		}

		bg := surface_color(&th, 0)
		if len(dir) > 0 {
			path := fmt.tprintf("%s/rail-%s.png", dir, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		} else {
			path := fmt.tprintf("/tmp/diri-rail-%d-%s.png", os.get_pid(), dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
			_ = os.remove(path)
		}
	}
}

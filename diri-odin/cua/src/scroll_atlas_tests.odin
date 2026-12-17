package cua

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
test_scroll_atlas_multipage_dedup_and_bidirectional_jump :: proc(t: ^testing.T) {
	atlas: Scroll_Atlas
	scroll_atlas_init(&atlas)
	defer scroll_atlas_destroy(&atlas)

	// Page 0 (top, scroll_y = 0.0)
	p0 := []Ui_Node{
		{role = .Static_Text, bounds = {0.1, 0.2, 0.5, 0.05}, label = "Executive Summary"},
		{role = .Button, bounds = {0.1, 0.4, 0.5, 0.05}, label = "Invoice #402"},
	}
	scroll_atlas_index_nodes(&atlas, p0, 0x1001)
	testing.expect_value(t, len(atlas.entries), 2)

	// Re-observing same viewport deduplicates instead of growing
	scroll_atlas_index_nodes(&atlas, p0, 0x1001)
	testing.expect_value(t, len(atlas.entries), 2)

	// Scroll down 1.2 pages -> Page 1 (scroll_y = 1.2)
	scroll_atlas_advance(&atlas, 1.2)
	p1 := []Ui_Node{
		{role = .Row, bounds = {0.1, 0.3, 0.6, 0.06}, label = "Q3 Churn Analysis"},
	}
	scroll_atlas_index_nodes(&atlas, p1, 0x1002)

	// Scroll down another 1.1 pages -> Page 2 (scroll_y = 2.3)
	scroll_atlas_advance(&atlas, 1.1)
	p2 := []Ui_Node{
		{role = .Row, bounds = {0.1, 0.5, 0.6, 0.06}, label = "Appendix B — Audit Logs"},
	}
	scroll_atlas_index_nodes(&atlas, p2, 0x1003)

	// Look up item seen 2.3 pages earlier ("Invoice #402"): must plan UPWARD jump (-2.3 pages)!
	m_up := scroll_atlas_find(&atlas, "Invoice #402")
	testing.expect(t, m_up.found, "should find Invoice #402 from page 0")
	testing.expect(t, math.abs(m_up.delta_pages - (-2.3)) < 0.01, "delta_pages should be -2.3")
	dir_up, steps_up, dy_up := scroll_atlas_plan_jump(m_up.delta_pages, 900.0)
	testing.expect_value(t, dir_up, "up")
	testing.expect(t, steps_up >= 1 && steps_up <= 2, "2.3 page jump should plan 1–2 dead-stop scrolls")
	testing.expect(t, dy_up < 0, "upward jump dy must be negative")

	// Offscreen hint formatting
	hint := scroll_atlas_summary_hint(&atlas, "Invoice #402", context.temp_allocator)
	testing.expect(t, strings.contains(hint, "not on screen; last seen 2.3 pages up in scroll atlas"), hint)

	// Scroll back up to 0.0 and look up "Appendix B" -> must plan DOWNWARD jump (+2.3 pages)!
	scroll_atlas_advance(&atlas, -2.3)
	m_dn := scroll_atlas_find(&atlas, "Missing|Appendix B")
	testing.expect(t, m_dn.found, "OR alternative should match Appendix B")
	testing.expect(t, math.abs(m_dn.delta_pages - 2.3) < 0.01, "delta_pages should be +2.3")
	dir_dn, steps_dn, dy_dn := scroll_atlas_plan_jump(m_dn.delta_pages, 900.0)
	testing.expect_value(t, dir_dn, "down")
	testing.expect(t, steps_dn >= 1 && steps_dn <= 2)
	testing.expect(t, dy_dn > 0, "downward jump dy must be positive")

	// Reset clears entries and scroll_y
	scroll_atlas_reset(&atlas)
	testing.expect_value(t, len(atlas.entries), 0)
	testing.expect_value(t, atlas.scroll_y, f32(0))
}

@(test)
test_scroll_atlas_bounds_and_zero_leak :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	{
		atlas: Scroll_Atlas
		scroll_atlas_init(&atlas)
		defer scroll_atlas_destroy(&atlas)

		// Push 40 distinct pages (> 32 page cap) and > 2,500 entries (> 2,048 cap)
		for page in 0 ..< 40 {
			scroll_atlas_advance(&atlas, 1.0)
			batch := make([]Ui_Node, 80, context.temp_allocator)
			for i in 0 ..< 80 {
				batch[i] = Ui_Node{
					role   = .Row,
					bounds = {0.1, f32(i % 20) * 0.04, 0.8, 0.03},
					label  = fmt.tprintf("Row p%d-i%d", page, i),
				}
			}
			scroll_atlas_index_nodes(&atlas, batch, u64(0x5000 + page))
		}
		testing.expect(t, len(atlas.entries) <= SCROLL_ATLAS_MAX_ENTRIES, "atlas entries must stay capped <= 2048")
		testing.expect(t, atlas.page_hash_len <= SCROLL_ATLAS_MAX_PAGES, "page hashes must stay capped <= 32")
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_scroll_atlas_cua_find_offscreen_hint_and_jump_to :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	page0_nodes := []Ui_Node{
		{native_id = 1, role = .Button, flags = {.Focusable, .Enabled}, bounds = {0.1, 0.2, 0.4, 0.06}, label = "PR #1374 Review"},
		{native_id = 2, role = .Button, flags = {.Focusable, .Enabled}, bounds = {0.1, 0.4, 0.4, 0.06}, label = "Approve"},
	}
	registry_add_mock(&reg, "mock:feed", .Mock_Surface, "GitHub PR", "Safari", page0_nodes)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. Observe page 0 (indexes "PR #1374 Review" at scroll_y = 0.0)
	_, oerr := registry_observe(&reg, &sm, "mock:feed", DEFAULT_AGENT_ID, .Tree, MAX_NODES, context.temp_allocator)
	testing.expect_value(t, oerr, "")

	// Swap visible mock viewport nodes to page 2 content (freeing cloned strings cleanly)
	// right as the page scrolls past page 0.
	m := registry_find_mock(&reg, "mock:feed")
	for mn in m.nodes {
		delete(mn.label)
		delete(mn.value)
	}
	clear(&m.nodes)
	append(&m.nodes, Ui_Node{
		native_id = 9,
		role      = .Button,
		flags     = {.Focusable, .Enabled},
		bounds    = {0.1, 0.5, 0.4, 0.06},
		label     = strings.clone("Merge pull request"),
		value     = strings.clone(""),
	})

	// 2. Scroll down ~2.0 pages via `cua_act` (post-scroll observe indexes page 2 at scroll_y = 2.0)
	s_args_v, _ := json.parse(transmute([]u8)string(`{
		"surface": "mock:feed",
		"actions": [
			{"op": "scroll", "dy": 720},
			{"op": "scroll", "dy": 720}
		]
	}`), allocator = context.temp_allocator)
	_, serr := mcp_dispatch_tool(&ctx, "cua_act", s_args_v.(json.Object), context.temp_allocator)
	testing.expect(t, !serr)

	// 3. `cua_find` for offscreen item must report `scroll_atlas_summary` pointing UP!
	f_args_v, _ := json.parse(transmute([]u8)string(`{
		"surface": "mock:feed",
		"find": "PR #1374 Review"
	}`), allocator = context.temp_allocator)
	f_out, f_err := mcp_dispatch_tool(&ctx, "cua_find", f_args_v.(json.Object), context.temp_allocator)
	testing.expect(t, !f_err)
	testing.expect(t, strings.contains(f_out, "scroll_atlas_summary:"), f_out)
	testing.expect(t, strings.contains(f_out, "pages up in scroll atlas"), f_out)

	// 4. `op: "jump_to"` uses atlas delta to jump back up toward scroll_y = 0.0!
	j_args_v, _ := json.parse(transmute([]u8)string(`{
		"surface": "mock:feed",
		"actions": [{"op": "jump_to", "name": "PR #1374 Review"}]
	}`), allocator = context.temp_allocator)
	_, j_err := mcp_dispatch_tool(&ctx, "cua_act", j_args_v.(json.Object), context.temp_allocator)
	testing.expect(t, !j_err)

	sess := session_find_by_surface(&sm, "mock:feed")
	testing.expect(t, sess != nil)
	testing.expect(t, sess.atlas.scroll_y < 0.25, "jump_to must jump atlas scroll_y back up to page 0")
}

package diri

import "core:testing"

// Which page ⌘K shows is part of the open palette: closing it by any route forgets the page, and a
// palette opened again in the same frame starts at the root.
@(test)
test_cmd_page_closes_with_the_palette :: proc(t: ^testing.T) {
	b: Behavior_State
	_, open := cmd_page(&b)
	testing.expect(t, !open)
	cmd_page_set(&b, .Agents) // nothing is open to show it
	testing.expect_value(t, cmd_page(&b), Cmd_Page.Root)

	palette := Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, roving_count = 5, roving_index = 3}
	testing.expect(t, behavior_open_overlay(&b, palette))
	for page in ([]Cmd_Page{.Agents, .Folders, .Hosts}) { // one replaces another: never two at once
		b.overlays[0].roving_index = 3
		cmd_page_set(&b, page)
		testing.expect_value(t, cmd_page(&b), page)
		testing.expect_value(t, b.overlays[0].roving_index, 0)
	}
	testing.expect(t, behavior_open_overlay(&b, Overlay_Layer{id = ID_CONTEXT_MENU}))
	testing.expect_value(t, cmd_page(&b), Cmd_Page.Hosts) // a menu above it doesn't turn the page
	_, _ = behavior_dismiss_top(&b)
	_, _ = behavior_dismiss_top(&b)
	testing.expect(t, behavior_open_overlay(&b, palette))
	testing.expect_value(t, cmd_page(&b), Cmd_Page.Root)
}

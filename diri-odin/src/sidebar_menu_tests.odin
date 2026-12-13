package diri

import "core:fmt"
import "core:testing"

// The project filter menu lists every project; with many it stops at SBG_MENU_MAX_ROWS and scrolls
// (wheel and keyboard) instead of running off the bottom of the window.
@(test)
test_sbg_scope_menu_max_height :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.sbg.win_h = 900
	app.group_count = 30
	for g in 0 ..< app.group_count {
		name := fmt.tprintf("project-%d", g)
		copy(app.groups[g].name_buf[:], name)
		app.groups[g].name_len = len(name)
	}
	sbg_open_scope_menu(app, Rect{200, 40, 24, 24}, false)
	m := &app.sbg.menu
	testing.expect(t, m.count > SBG_MENU_MAX_ROWS)
	testing.expect_value(t, m.rect.h, f32(SBG_MENU_MAX_ROWS) * SBG_MENU_ROW + 10)
	testing.expect_value(t, m.scroll, f32(0))

	// The last row comes into view from the keyboard and sits at the menu's bottom edge.
	sbg_menu_follow(app, m.count - 1)
	last := sbg_menu_item_rect(m, m.count - 1)
	testing.expect(t, last.y + last.h <= m.rect.y + m.rect.h)
	testing.expect(t, last.y >= m.rect.y)

	// The wheel can't scroll past either end.
	sbg_menu_wheel(app, 0, 0, -10_000)
	testing.expect_value(t, m.scroll, f32(m.count) * SBG_MENU_ROW - (m.rect.h - 10))
	sbg_menu_wheel(app, 0, 0, 10_000)
	testing.expect_value(t, m.scroll, f32(0))

	// A short window caps it further.
	app.sbg.win_h = 300
	sbg_open_scope_menu(app, Rect{200, 40, 24, 24}, false)
	testing.expect(t, m.rect.y + m.rect.h <= 300)

	// A short list keeps its natural height.
	app.sbg.win_h = 900
	app.group_count = 3
	sbg_open_scope_menu(app, Rect{200, 40, 24, 24}, false)
	testing.expect_value(t, m.rect.h, f32(m.count) * SBG_MENU_ROW + 10)
}

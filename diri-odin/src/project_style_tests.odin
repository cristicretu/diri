package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
pst_file :: proc() -> string {
	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	return fmt.aprintf("%s/diri-pstyle-%d-%d.json", base, os.get_pid(), time.tick_now()._nsec)
}

@(private = "file")
pst_free :: proc(s: ^Project_Style_Store) {
	for e in s.entries do delete(e.path, runtime.heap_allocator())
	delete(s.entries)
}

@(test)
test_project_style_round_trip :: proc(t: ^testing.T) {
	path := pst_file()
	defer delete(path)
	defer os.remove(path)

	a := Project_Style_Store{path = path}
	defer pst_free(&a)
	project_style_set(&a, "/Users/me/anara/", {icon = project_style_glyph_id("money"), color = project_style_color_id("green")})
	project_style_set(&a, "/Users/me/notes", {icon = project_style_glyph_id("book")})
	project_style_set(&a, "/Users/me/site", {color = project_style_color_id("blue")})
	testing.expect(t, os.exists(path), "saved on set")
	testing.expect(t, !os.exists(fmt.tprintf("%s.tmp", path)), "temp file renamed away")

	b := Project_Style_Store{path = path}
	defer pst_free(&b)
	testing.expect_value(t, project_style_get(&b, "/Users/me/anara"), Project_Style{icon = project_style_glyph_id("money"), color = project_style_color_id("green")})
	testing.expect_value(t, project_style_get(&b, "/Users/me/notes"), Project_Style{icon = project_style_glyph_id("book")})
	testing.expect_value(t, project_style_get(&b, "/Users/me/site"), Project_Style{color = project_style_color_id("blue")})
	testing.expect_value(t, project_style_get(&b, "/Users/me/other"), Project_Style{})

	// Automatic clears the entry, and the file no longer names it.
	project_style_set(&b, "/Users/me/notes", {})
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, !strings.contains(string(raw), "notes"), "automatic entries are not written")
	c := Project_Style_Store{path = path}
	defer pst_free(&c)
	testing.expect_value(t, project_style_get(&c, "/Users/me/notes"), Project_Style{})
}

@(test)
test_project_style_unknown_names_fall_back :: proc(t: ^testing.T) {
	s := Project_Style_Store{memory = true, loaded = true}
	defer pst_free(&s)
	project_style_parse(&s, transmute([]u8)string(`{"version":1,"projects":{"/a":{"icon":"no-such","color":"chartreuse"},"/b":{"icon":"rocket"},"/c":3}}`))
	testing.expect_value(t, project_style_get(&s, "/a"), Project_Style{})
	testing.expect_value(t, project_style_get(&s, "/b"), Project_Style{icon = project_style_glyph_id("rocket")})
	testing.expect_value(t, project_style_get(&s, "/c"), Project_Style{})
	bad := Project_Style_Store{memory = true, loaded = true}
	project_style_parse(&bad, transmute([]u8)string(`not json`))
	testing.expect_value(t, len(bad.entries), 0)
}

@(test)
test_project_style_automatic_draws_nothing :: proc(t: ^testing.T) {
	// The automatic style leaves the tile to the detected favicon / letter.
	dl: Draw_List
	th := Theme{}
	testing.expect(t, !project_style_draw(&dl, {}, "anara", 10, 10, 14, &th), "automatic falls back")
	lb: [8]u8
	testing.expect_value(t, project_style_letter("anara", &lb), "A")
	testing.expect_value(t, project_style_letter("", &lb), "")
}

@(test)
test_project_style_names_unique :: proc(t: ^testing.T) {
	testing.expect_value(t, PS_GLYPH_COUNT, 56)
	for a, i in PS_GLYPHS {
		testing.expect_value(t, project_style_glyph_id(a), u8(i + 1))
	}
	for c, i in PS_COLORS {
		testing.expect_value(t, project_style_color_id(c.name), u8(i + 1))
	}
}

@(test)
test_project_style_keyboard_nav :: proc(t: ^testing.T) {
	g0 := PS_ITEM_GLYPH0
	testing.expect_value(t, project_style_nav(g0, .Left, 0), g0) // stays in its row
	testing.expect_value(t, project_style_nav(g0, .Right, 0), g0 + 1)
	testing.expect_value(t, project_style_nav(g0 + 7, .Right, 7), g0 + 7)
	testing.expect_value(t, project_style_nav(g0, .Up, 0), 0) // to the colour row
	testing.expect_value(t, project_style_nav(g0 + 7, .Up, 7), PS_ITEM_GLYPH0 - 1)
	testing.expect_value(t, project_style_nav(0, .Down, 0), g0)
	testing.expect_value(t, project_style_nav(g0 + 9, .Down, 1), g0 + 17)
	last := PS_ITEM_AUTO - 1
	testing.expect_value(t, project_style_nav(last, .Down, 7), PS_ITEM_AUTO)
	testing.expect_value(t, project_style_nav(PS_ITEM_AUTO, .Up, 3), g0 + (PS_GRID_ROWS - 1) * PS_COLS + 3)
	testing.expect_value(t, project_style_nav(PS_ITEM_AUTO, .Down, 3), PS_ITEM_AUTO)
}

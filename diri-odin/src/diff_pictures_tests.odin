package diri

import "base:runtime"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Three solid red 12 × 7 images and the existing red/blue/green animation.
@(private = "file")
picture_bytes :: proc(ext: string) -> string {
	encoded := ""
	switch ext {
	case "gif": return string(#load("testdata/media/three.gif"))
	case "png": encoded = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAHAQMAAAAGfD5nAAAAA1BMVEX/AAAZ4gk3AAAAC0lEQVQI12NgwAIAABUAATIdOWAAAAAASUVORK5CYII="
	case "jpg": encoded = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/2wBDAQMDAwQDBAgEBAgQCwkLEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBD/wAARCAAHAAwDAREAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAj/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFgEBAQEAAAAAAAAAAAAAAAAAAAcJ/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAAwDAQACEQMRAD8AnRDGqYD/2Q=="
	case "webp": encoded = "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoMAAcAAgA0JaACdLoB+AADsAD+8MQL/yC5YXXI1/8gP+QH/ID/+PIAAAA="
	}
	data, _ := base64.decode(encoded, allocator = context.temp_allocator)
	return string(data)
}

@(test)
test_diff_picture_layout :: proc(t: ^testing.T) {
	old, fresh := Diff_Picture{w = 400, h = 200}, Diff_Picture{w = 200, h = 600}
	for width in ([2]f32{720, 390}) {
		h := diff_picture_height(.Modified, width)
		row := Rect{12, 36, width, h}
		c, r := diff_picture_layout(row, .Modified, {&old, &fresh})
		testing.expect(t, r[0].w == 2*r[1].w && abs(3*r[0].h-r[1].h) < 0.001)
		testing.expect(t, r[1].h <= DIFF_PICTURE_H-54 && r[0].w <= c[0].w-32)
		if width > 480 do testing.expect(t, c[0].y == c[1].y && c[0].x+c[0].w == c[1].x && h == c[0].h)
		else do testing.expect(t, c[0].x == c[1].x && c[0].y+c[0].h == c[1].y && h == c[0].h*2)
		for s in ([2]Diff_File_Status{.Added, .Deleted}) {
			cells, _ := diff_picture_layout(row, s, {})
			testing.expect(t, cells[int(s == .Added)].w == width && diff_picture_height(s, width) == DIFF_PICTURE_H)
		}
	}
	testing.expect(t, diff_picture_path("icon.JPEG") && !diff_picture_path("archive.bin"))
}

@(private = "file")
picture_expect :: proc(t: ^testing.T, p: ^Diff_Patch, fi: int, side: int, want: string) {
	im: Diff_Picture
	diff_picture_source(&im, p, i32(fi), side)
	defer diff_picture_drop(&im)
	got, err := diff_picture_read(&im)
	testing.expectf(t, err == .None && got == want, "%s side %d, %v, got %d bytes, want %d", im.rel, side, err, len(got), len(want))
}

@(test)
test_diff_picture_revisions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, e := os.make_directory_temp("", "diri-picture-revs-", context.temp_allocator)
	if !testing.expect(t, e == nil) do return
	defer wl_remove_tree(root)
	repo := wtc_realpath(root)
	when ODIN_OS == .Windows do repo = win_path_long(repo)
	git :: proc(t: ^testing.T, repo: string, args: []string) {
		_, ok := cp_git(repo, args)
		testing.expect(t, ok, args[0])
	}
	git(t, repo, {"init", "-q", "-b", "main"})
	git(t, repo, {"config", "core.autocrlf", "false"})
	git(t, repo, {"config", "user.name", "Ada"})
	git(t, repo, {"config", "user.email", "ada@example.com"})
	file := fmt.tprintf("%s/icon 1.png", repo)
	base, head, index, work := picture_bytes("png"), picture_bytes("jpg"), picture_bytes("gif"), picture_bytes("webp")
	_ = os.write_entire_file(file, base)
	git(t, repo, {"add", "."})
	git(t, repo, {"commit", "-qm", "base"})
	git(t, repo, {"switch", "-qc", "feature"})
	_ = os.write_entire_file(file, head)
	git(t, repo, {"commit", "-qam", "head"})
	tid :: "pictures"
	git(t, repo, {"update-ref", checkpoint_pre_ref(tid, 1), "main"})
	git(t, repo, {"update-ref", checkpoint_turn_ref(tid, 1), "HEAD"})
	_ = os.write_entire_file(file, index)
	git(t, repo, {"add", "."})
	_ = os.write_entire_file(file, work)
	Case :: struct {scope: Diff_Scope, filter: Diff_Filter, old, fresh: string}
	for c in ([]Case{{.Uncommitted, .All, head, work}, {.Branch, .All, base, work}, {.Turn, .All, base, head},
	                 {.Uncommitted, .Unstaged, index, work}, {.Uncommitted, .Staged, head, index}}) {
		p, _, err := diff_load(repo, tid, c.scope, context.allocator, c.filter)
		defer diff_patch_destroy(&p)
		if !testing.expectf(t, err == "" && len(p.files) == 1 && p.pictures != nil, "%v %v %s", c.scope, c.filter, err) do continue
		// Moving the index after a staged patch was built must not change its preview.
		if c.filter == .Staged do git(t, repo, {"add", "."})
		picture_expect(t, &p, 0, 0, c.old)
		picture_expect(t, &p, 0, 1, c.fresh)
	}
	_ = os.remove(file)
	_ = os.write_entire_file(fmt.tprintf("%s/new.gif", repo), index)
	_ = os.write_entire_file(fmt.tprintf("%s/asset.bin", repo), "a\x00b")
	p, _, _ := diff_load(repo, tid, .Uncommitted, context.allocator)
	defer diff_patch_destroy(&p)
	if !testing.expect_value(t, len(p.files), 3) do return
	testing.expect(t, p.files[0].status == .Deleted && p.files[1].binary && !diff_picture_file(&p.files[1]) && p.files[2].status == .Added)
	picture_expect(t, &p, 0, 0, head)
	picture_expect(t, &p, 2, 1, index)
}

@(test)
test_diff_picture_parent :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	for name in ([]string{"api", "web"}) {
		repo := fmt.tprintf("%s/%s", root, name)
		file := fmt.tprintf("%s/src/icon.png", repo)
		_ = os.write_entire_file(file, picture_bytes(name == "api" ? "png" : "gif"))
		_, _ = cp_git(repo, {"add", "src/icon.png"})
		_, _ = cp_git(repo, {"commit", "-qm", "icon"})
		_ = os.write_entire_file(file, picture_bytes(name == "api" ? "jpg" : "webp"))
	}
	s := changes_discover(root)
	defer changes_release(s)
	for name in ([]string{"api", "web"}) {
		path := fmt.tprintf("%s/src/icon.png", name)
		i := changes_find(s, path)
		if !testing.expect(t, i >= 0) do continue
		v: Changes_Selection
		res, e := changes_preview(s, i, &v)
		if !testing.expectf(t, res != nil && e == .None && !v.writable, "%s %v", path, e) do continue
		defer diff_result_free(res)
		testing.expect(t, res.patch.files[0].new_path == path && path_same(res.cwd, fmt.tprintf("%s/%s", root, name)))
		picture_expect(t, &res.patch, 0, 0, picture_bytes(name == "api" ? "png" : "gif"))
		picture_expect(t, &res.patch, 0, 1, picture_bytes(name == "api" ? "jpg" : "webp"))
	}
}

@(test)
test_diff_picture_formats_limits :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir, e := os.make_directory_temp("", "diri-picture-formats-", context.temp_allocator)
	if !testing.expect(t, e == nil && diri_os_headless_init(2, 1)) do return
	defer wl_remove_tree(dir)
	root := wtc_realpath(dir)
	when ODIN_OS == .Windows do root = win_path_long(root)
	c := new(Diff_Picture_Cache, context.temp_allocator)
	for ext in ([]string{"png", "jpg", "gif", "webp"}) {
		name := fmt.tprintf("red.%s", ext)
		_ = os.write_entire_file(fmt.tprintf("%s/%s", root, name), picture_bytes(ext))
		im := Diff_Picture{key = {top = root, rel = name}}
		if !testing.expect_value(t, diff_picture_load(&im, c), .None) do continue
		defer { diff_picture_remove(im.path); delete(im.path, runtime.heap_allocator()) }
		cp := strings.clone_to_cstring(im.path, context.temp_allocator)
		w, h: f32
		st := diri_os_image_slot(cp, &w, &h, nil, nil, nil, nil)
		// Non-Apple systems without a system WebP codec can only show the error.
		if ODIN_OS != .Darwin && ext == "webp" && st == -1 do continue
		testing.expectf(t, st == 1 && w == f32(im.w) && h == f32(im.h), "%s %v %v", ext, w, h)
		if ext == "gif" {
			delays: [8]f32
			testing.expect_value(t, diri_os_image_frames(cp, raw_data(delays[:]), 8), i32(3))
			testing.expect_value(t, diri_os_image_show_frame(cp, 0), i32(0))
		}
	}
	im := Diff_Picture{key = {top = root, rel = "bad.png"}}
	file := fmt.tprintf("%s/bad.png", root)
	testing.expect_value(t, diff_picture_message(diff_picture_load(&im, c)), "Couldn’t read image")
	_ = os.write_entire_file(file, "broken")
	testing.expect_value(t, diff_picture_message(diff_picture_load(&im, c)), "Couldn’t decode image")
	huge := picture_bytes("png")
	raw := transmute([]u8)huge
	raw[18], raw[22] = 32, 32
	_ = os.write_entire_file(file, raw)
	testing.expect_value(t, diff_picture_message(diff_picture_load(&im, c)), "Image too large to preview")
	_ = os.write_entire_file(file, make([]u8, DIFF_PICTURE_BYTES+1, context.temp_allocator))
	testing.expect_value(t, diff_picture_load(&im, c), .Large)
}

@(private = "file")
picture_frame :: proc(t: ^testing.T, app: ^App_State, w, h: f32, dark := true, path := "", settle := false) {
	qcap: i32
	q := diri_os_headless_quad_buf(&qcap)
	th := theme_build(.Neutral, dark, false)
	bg := th.surfaces[1]
	bg[3] = 1
	pane := Rect{0, 0, w, h}
	for k in 0 ..< 500 {
		diri_os_headless_frame_tick()
		dl := Draw_List{quads = q, cap = qcap, clip = pane}
		draw_rect(&dl, pane, bg)
		ime: [4]f32
		_ = diff_view_draw(&dl, &th, app, pane, -1, -1, true, false, 1.0/60, &ime)
		_ = zoom_frame(&dl, &th, w, h, 1.0/60)
		if g_diff_pictures != nil && g_diff_pictures.busy > 0 {
			time.sleep(5*time.Millisecond)
			continue
		}
		if k < (settle ? 48 : 2) do continue
		if path != "" do testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]))
		return
	}
	testing.expect(t, false, "background picture reads timed out")
}

// Exercise the real viewport loop, platform image slots, hit testing and zoom.
// Optional screenshots use a local demo repository with the same ordering.
@(test)
test_diff_picture_viewport_zoom :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, e := os.make_directory_temp("", "diri-picture-scroll-", context.temp_allocator)
	if !testing.expect(t, e == nil) do return
	defer wl_remove_tree(dir)
	repo := wtc_realpath(dir)
	when ODIN_OS == .Windows do repo = win_path_long(repo)
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "core.autocrlf", "false"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	file := fmt.tprintf("%s/000.png", repo)
	_ = os.write_entire_file(file, picture_bytes("png"))
	_, _ = cp_git(repo, {"add", "."})
	_, _ = cp_git(repo, {"commit", "-qm", "icon"})
	_ = os.write_entire_file(file, picture_bytes("gif"))
	for i in 1 ..< 200 do _ = os.write_entire_file(fmt.tprintf("%s/%03d.png", repo, i), picture_bytes("png"))
	png := os.get_env("DIRI_PICTURE_PNG", context.temp_allocator)
	demo := os.get_env("DIRI_PICTURE_REPO", context.temp_allocator)
	if png != "" && demo != "" do repo = demo
	p, _, err := diff_load(repo, "", .Uncommitted, context.allocator)
	defer diff_patch_destroy(&p)
	if !testing.expect(t, err == "" && p.pictures != nil && len(p.files) >= 2) do return
	old_view := new(Diff_View)
	old_zoom := new(Attachment_Zoom)
	swap_big(old_view, &g_dv)
	swap_big(old_zoom, &g_zoom)
	defer {
		ftree_destroy(&g_dv.ctree)
		delete(g_dv.crows)
		delete(g_dv.rows)
		delete(g_dv.row_y)
		delete(g_dv.file_row)
		delete(g_dv.stops)
		delete(g_dv.gaps)
		delete(g_zoom.path)
		delete(g_zoom.list)
		swap_big(old_view, &g_dv)
		swap_big(old_zoom, &g_zoom)
		free(old_view)
		free(old_zoom)
	}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	if !testing.expect(t, diri_os_headless_init(2, 1)) do return
	app := new(App_State)
	defer free(app)
	changes_test_source(app, repo)
	res := Diff_Result{patch = p, serial = 1, scope = .Uncommitted, cwd = repo, label="Uncommitted, vs HEAD"}
	g_dv.scope, g_dv.res = .Uncommitted, &res
	ws_set(g_dv.cwd[:], &g_dv.cwd_len, repo)
	diff_view_build_rows(&g_dv, 710)
	testing.expect(t, g_diff_pictures == nil)
	defer diff_picture_shutdown()
	frame :: picture_frame
	frame(t, app, 960, 310)
	if !testing.expect_value(t, g_zoom.prev_n, 2) do return
	if repo != demo {
		if !testing.expect_value(t, len(p.files), 200) do return
		for &im in g_diff_pictures.slots do testing.expect(t, im.rel == "" || im.rel == "000.png", "only the visible pair was read")
	}
	paths := [2]string{strings.clone(zoom_thumb_path(&g_zoom.prev[0]), context.temp_allocator), strings.clone(zoom_thumb_path(&g_zoom.prev[1]), context.temp_allocator)}
	if repo == demo {
		frame(t, app, 960, 570, true, fmt.tprintf("%s/01-dark.png", png))
		frame(t, app, 960, 570, false, fmt.tprintf("%s/02-light.png", png))
		frame(t, app, 430, 530, true, fmt.tprintf("%s/03-narrow.png", png))
		frame(t, app, 960, 590)
	}
	for side in 0 ..< 2 {
		r := g_zoom.prev[side].hit
		ev := Event{kind = .Mouse_Down, x = r.x+r.w/2, y = r.y+r.h/2}
		testing.expect(t, zoom_thumb_event(app, ev, ev.y))
		when ODIN_OS == .Darwin {
			drag := diri_media_drag_path(ev.x+10, ev.y)
			// The old one is a copy that outlives the preview; the new one is the file itself.
			testing.expect(t, drag != nil && string(drag) != paths[side] && os.exists(string(drag)) && !zoom_is_open())
			if side == 1 do testing.expect_value(t, string(drag), fmt.tprintf("%s/%s", repo, p.files[0].new_path))
			testing.expect(t, zoom_thumb_event(app, ev, ev.y))
		}
		ev.kind = .Mouse_Up
		testing.expect(t, media_press_event(app, ev, ev.y))
		testing.expect(t, zoom_is_open() && g_zoom.path == paths[side] && os.exists(g_zoom.path))
		path := png == "" ? "" : fmt.tprintf("%s/0%d-zoom.png", png, 4+side)
		frame(t, app, 960, 590, true, path, true)
		testing.expect(t, g_zoom.pic.fit.w > r.w && g_zoom.pic.fit.h > r.h)
		zoom_close()
		frame(t, app, 960, 590, true, "", true)
		testing.expect(t, !zoom_is_active())
	}
	if repo == demo {
		if !testing.expect(t, len(p.files) >= 8, "expected the eight-file demo") do return
		for fi, k in ([3]int{1, 3, 6}) {
			g_dv.scroll.offset = g_dv.row_y[g_dv.file_row[fi]]
			frame(t, app, 960, k == 1 ? 654 : 570, k != 1, fmt.tprintf("%s/0%d-files.png", png, k+6))
		}
	} else {
		height := g_dv.scroll.content_h
		g_dv.scroll.offset = g_dv.row_y[g_dv.file_row[150]]
		frame(t, app, 960, 310)
		testing.expect_value(t, g_dv.scroll.content_h, height)
		if testing.expect_value(t, g_zoom.prev_n, 1) do testing.expect_value(t, g_zoom.prev[0].key, ZOOM_KEY_DIFF | 301)
		for fi in 151 ..= 170 {
			g_dv.scroll.offset = g_dv.row_y[g_dv.file_row[fi]]
			frame(t, app, 960, 310)
		}
		testing.expect(t, !os.exists(paths[0]) && !os.exists(paths[1]), "oldest pair evicted")
		if !testing.expect_value(t, g_zoom.prev_n, 1) do return
		paths[0] = strings.clone(zoom_thumb_path(&g_zoom.prev[0]), context.temp_allocator)
	}
	diff_picture_end_frame()
	for path in paths {
		testing.expect(t, !os.exists(path) && !os.exists(path[:strings.last_index_byte(path, '/')]), "snapshot removed after closing")
	}
}

// One frame, with no wait for anything still loading. Returns how many pictures it showed.
@(private = "file")
picture_frame_once :: proc(app: ^App_State) -> int {
	qcap: i32
	q := diri_os_headless_quad_buf(&qcap)
	th := theme_build(.Neutral, true, false)
	pane := Rect{0, 0, 960, 310}
	dl := Draw_List{quads = q, cap = qcap, clip = pane}
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = diff_view_draw(&dl, &th, app, pane, -1, -1, true, false, 1.0/60, &ime)
	_ = zoom_frame(&dl, &th, 960, 310, 1.0/60)
	return g_zoom.prev_n
}

// A refresh that changes nothing keeps the pictures on screen, and so does scrolling on to text and
// back. What is dragged out or copied is a file that stays. A photo stored on its side keeps its shape.
@(test)
test_diff_picture_refresh_and_files :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, e := os.make_directory_temp("", "diri-picture-refresh-", context.temp_allocator)
	if !testing.expect(t, e == nil) do return
	defer wl_remove_tree(dir)
	repo := wtc_realpath(dir)
	when ODIN_OS == .Windows do repo = win_path_long(repo)
	old_data := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.git/diri-data", repo)
	defer g_test_data_dir = old_data
	for args in ([][]string{{"init", "-q", "-b", "main"}, {"config", "core.autocrlf", "false"}, {"config", "user.name", "Ada"}, {"config", "user.email", "ada@example.com"}}) {
		_, _ = cp_git(repo, args)
	}
	file := fmt.tprintf("%s/a.jpg", repo)
	_ = os.write_entire_file(file, picture_bytes("jpg"))
	_ = os.write_entire_file(fmt.tprintf("%s/b.png", repo), picture_bytes("png"))
	_, _ = cp_git(repo, {"add", "."})
	_, _ = cp_git(repo, {"commit", "-qm", "pictures"})
	_, _ = cp_git(repo, {"mv", "b.png", "c.png"})
	// The same 12 x 7 picture, marked as lying on its side (EXIF orientation 6).
	EXIF :: "\xff\xe1\x00\x22Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00"
	jpg := picture_bytes("jpg")
	_ = os.write_entire_file(file, strings.concatenate({jpg[:2], EXIF, jpg[2:]}, context.temp_allocator))
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 200 do fmt.sbprintf(&b, "line %d\n", i)
	_ = os.write_entire_file(fmt.tprintf("%s/z.txt", repo), strings.to_string(b))

	load :: proc(repo: string) -> ^Diff_Result {
		r := new(Diff_Result)
		r.patch, _, _ = diff_load(repo, "", .Uncommitted, context.allocator)
		r.scope, r.cwd, r.label = .Uncommitted, repo, "Uncommitted, vs HEAD"
		return r
	}
	refresh :: proc(repo: string) {
		old := g_dv.res
		diff_view_on_result(old, load(repo))
		diff_patch_destroy(&old.patch)
		free(old)
	}
	old_view, old_zoom := new(Diff_View), new(Attachment_Zoom)
	swap_big(old_view, &g_dv)
	swap_big(old_zoom, &g_zoom)
	defer {
		diff_patch_destroy(&g_dv.res.patch)
		free(g_dv.res)
		ftree_destroy(&g_dv.ctree)
		delete(g_dv.crows)
		delete(g_dv.rows)
		delete(g_dv.row_y)
		delete(g_dv.file_row)
		delete(g_dv.stops)
		delete(g_dv.gaps)
		swap_big(old_view, &g_dv)
		swap_big(old_zoom, &g_zoom)
		free(old_view)
		free(old_zoom)
	}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	if !testing.expect(t, diri_os_headless_init(2, 1)) do return
	app := new(App_State)
	defer free(app)
	changes_test_source(app, repo)
	g_dv.scope, g_dv.res = .Uncommitted, load(repo)
	if !testing.expect_value(t, len(g_dv.res.patch.files), 3) do return
	ws_set(g_dv.cwd[:], &g_dv.cwd_len, repo)
	// The Changes pane is open in the app, which is what keeps the previews.
	was_n, was_active, was_first := g_app.agent_count, g_app.active_agent, new(Agent_Thread)
	swap_big(was_first, &g_app.agents[0])
	g_app.agent_count = 0
	g_app.active_agent = diff_agent_alloc(&g_app, 0)
	defer {
		swap_big(was_first, &g_app.agents[0])
		free(was_first)
		g_app.agent_count, g_app.active_agent = was_n, was_active
	}
	if !testing.expect(t, diff_view_is_open(&g_app)) do return
	defer diff_picture_shutdown()
	diff_view_build_rows(&g_dv, 710)

	top :: proc(fi: int) -> f32 {return g_dv.row_y[g_dv.file_row[fi]]}
	for fi in 0 ..< 2 { // changed, then only renamed
		g_dv.scroll.offset = top(fi)
		picture_frame(t, app, 960, 310)
		shown := g_zoom.prev_n
		testing.expect(t, shown >= 2)
		refresh(repo)
		testing.expectf(t, picture_frame_once(app) == shown, "file %d stays through a refresh", fi)
	}
	g_dv.scroll.offset = top(0)
	picture_frame(t, app, 960, 310)
	before, after := g_zoom.prev[0], g_zoom.prev[1]
	testing.expect(t, before.r.w > before.r.h)
	when ODIN_OS == .Darwin do testing.expect(t, after.r.h > after.r.w, "a photo on its side is drawn upright")

	old_path, new_path := strings.clone(zoom_thumb_path(&before), context.temp_allocator), strings.clone(zoom_thumb_path(&after), context.temp_allocator)
	kept := zoom_file(before.key, old_path)
	testing.expect(t, kept != old_path && strings.has_suffix(kept, "/a.jpg"))
	testing.expect_value(t, zoom_file(before.key, old_path), kept)
	testing.expect(t, path_same(zoom_file(after.key, new_path), file))

	g_dv.scroll.offset = top(2) + 400
	testing.expect_value(t, picture_frame_once(app), 0)
	testing.expect_value(t, picture_frame_once(app), 0)
	g_dv.scroll.offset = top(0)
	testing.expect(t, picture_frame_once(app) >= 2, "the pictures are still there after scrolling back")

	// Changed on disk: until the refresh the old preview is no longer the file, then the new one loads.
	_ = os.write_entire_file(file, picture_bytes("gif"))
	testing.expect(t, !path_same(zoom_file(after.key, new_path), file))
	refresh(repo)
	picture_frame(t, app, 960, 310)
	testing.expect(t, zoom_thumb_path(&g_zoom.prev[0]) == old_path && zoom_thumb_path(&g_zoom.prev[1]) != new_path)

	g_app.agent_count = 0 // the pane closes
	diff_picture_end_frame()
	testing.expect(t, g_diff_pictures == nil && !os.exists(old_path) && os.exists(kept))
	got, _ := os.read_entire_file_from_path(kept, context.temp_allocator)
	testing.expect(t, string(got) == picture_bytes("jpg"), "what was dragged out is still the old picture")
}

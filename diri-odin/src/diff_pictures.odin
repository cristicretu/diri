package diri

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// The patch owns only the range. Neither diff prefetch nor building the row
// table reads a picture. Git's full index line pins blobs even if HEAD or the
// index moves before the row scrolls into view.
Diff_Picture_Range :: struct {
	top, from, to: string,
	prefix: int, // parent projects prepend the child name to both display paths
	version: Changes_Version, // parent projects: the one file, which must not have changed since
	disk: []Changes_Version, // by file, when the new side is the work tree's copy
	id: u64,
}

diff_picture_path :: proc(path: string) -> bool {
	buf: [4]u8
	ext, _ := file_ext_lower(path, buf[:])
	return ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "gif" || ext == "webp"
}

diff_picture_file :: proc(f: ^Diff_File) -> bool {
	return f.hunk_count == 0 && diff_picture_path(diff_file_display_path(f))
}

diff_picture_range :: proc(p: ^Diff_Patch, top, from, to: string) {
	for &f in p.files {
		if !diff_picture_file(&f) do continue
		a := p.allocator
		r := new(Diff_Picture_Range, a)
		r.top, r.from, r.to = strings.clone(top, a), strings.clone(from, a), strings.clone(to, a)
		append(&p.ctx_texts, r.top, r.from, r.to)
		p.pictures = r
		return
	}
}

// Background only. What tells an unchanged picture from a new one after a refresh: a file's size and
// time on disk. A rename alone has no blob ids, so there the commit stands in for a name like HEAD.
diff_picture_stamp :: proc(p: ^Diff_Patch) {
	r := p.pictures
	if r == nil do return
	if r.to == "" do r.disk = make([]Changes_Version, len(p.files), p.allocator)
	named := false
	for &f, i in p.files {
		if !diff_picture_file(&f) do continue
		named |= f.index_at == 0 && diff_picture_pair(f.status)
		if r.to == "" && f.status != .Deleted do r.disk[i], _ = changes_file_version(r.top, f.new_path)
	}
	if !named do return
	for rev in ([2]^string{&r.from, &r.to}) {
		if rev^ == "" || changes_oid(rev^) do continue
		if id, ok := cp_resolve_commit(r.top, rev^); ok && changes_oid(id) {
			rev^ = strings.clone(id, p.allocator)
			append(&p.ctx_texts, rev^)
		}
	}
}

diff_picture_range_free :: proc(p: ^Diff_Patch) {
	if p.pictures == nil do return
	delete(p.pictures.disk, p.allocator)
	free(p.pictures, p.allocator)
}

DIFF_PICTURE_BYTES :: 8 << 20
DIFF_PICTURE_PIXELS :: 16 << 20

Diff_Picture_Error :: enum {None, Unreadable, Large, Invalid}

diff_picture_message :: proc(err: Diff_Picture_Error) -> string {
	switch err {
	case .None:       return "Loading…"
	case .Unreadable: return "Couldn’t read image"
	case .Invalid:    return "Couldn’t decode image"
	case .Large:      return "Image too large to preview"
	}
	return ""
}

// Which picture it is, whatever diff it is seen in: a refresh keeps the ones that stayed the same.
Diff_Picture_Key :: struct {
	top, rel: string,
	rev: string, // a blob's id, or what `rel` is read from; empty = the work tree
	blob: bool,
	version: Changes_Version, // the work tree's file
	patch: u64, // set when `rev` is a name that can move, such as the index
}

Diff_Picture :: struct {
	using key: Diff_Picture_Key, // owned copies: a refresh can free the patch during the read
	used, patch_id: u64,
	busy, ready, strict: bool,
	seen: Changes_Version, // the file that was read
	path: string, // private snapshot, shown here and by zoom; diff_picture_out is for other apps
	w, h, bytes: int,
	err: Diff_Picture_Error,
}

// A short request on stdin avoids temporary Git scripts. Bound the pipe's
// output as well as the decoded dimensions, including for a malformed blob.
diff_picture_blob :: proc(top, object: string) -> (string, Diff_Picture_Error) {
	if len(object) > 4000 do return "", .Unreadable
	r, w, err := os.pipe()
	if err != nil do return "", .Unreadable
	defer os.close(r)
	n, we := os.write_string(w, fmt.tprintf("%s\n", object))
	os.close(w)
	if we != nil || n != len(object)+1 do return "", .Unreadable
	g := Changes_Git{cwd = top, deadline = dterm_now_ms()+3000}
	res := changes_git(&g, {"cat-file", "--batch"}, DIFF_PICTURE_BYTES+128, stdin = r)
	if g.err == .Output_Limit do return "", .Large
	header := changes_take(&res, '\n')
	if !changes_oid(changes_take(&header, ' ')) || changes_take(&header, ' ') != "blob" do return "", .Unreadable
	size, ok := strconv.parse_int(header)
	if !ok || size < 0 || size != len(res)-1 do return "", .Unreadable
	if size > DIFF_PICTURE_BYTES do return "", .Large
	return res[:size], .None
}

diff_picture_read :: proc(im: ^Diff_Picture) -> (string, Diff_Picture_Error) {
	if !changes_relative(im.rel) do return "", .Unreadable
	if im.rev != "" do return diff_picture_blob(im.top, im.blob ? im.rev : fmt.tprintf("%s:%s", im.rev, im.rel))
	v, ok := changes_file_version(im.top, im.rel)
	if !ok || v.id == {} || im.strict && im.version != v do return "", .Unreadable
	im.seen = v
	if v.size > DIFF_PICTURE_BYTES do return "", .Large
	body, read := changes_read(fmt.tprintf("%s/%s", im.top, im.rel), v, DIFF_PICTURE_BYTES)
	return body, read ? .None : .Unreadable
}

// Points into the patch.
diff_picture_key :: proc(p: ^Diff_Patch, fi: i32, side: int) -> (key: Diff_Picture_Key) {
	r, f := p.pictures, &p.files[fi]
	path := side == 0 ? f.old_path : f.new_path
	key.top, key.rel = r.top, path[min(len(path), r.prefix):]
	key.rev = side == 0 ? r.from : r.to
	if key.rev == "" {
		key.version = r.version
		if r.version.id == {} && int(fi) < len(r.disk) do key.version = r.disk[fi]
		return
	}
	if f.index_at > 0 {
		line := p.text[f.index_at:]
		ids := changes_take(&line, '\n')
		if space := strings.index_byte(ids, ' '); space >= 0 do ids = ids[:space]
		if sep := strings.index(ids, ".."); sep > 0 {
			oid := side == 0 ? ids[:sep] : ids[sep+2:]
			if changes_oid(oid) {
				key.rev, key.blob = oid, true
				return
			}
		}
	}
	// A pure rename has no index line. Parent previews use the verified
	// child's base commit and repository-relative name.
	if !changes_oid(key.rev) do key.patch = r.id
	return
}

diff_picture_source :: proc(im: ^Diff_Picture, p: ^Diff_Patch, fi: i32, side: int) {
	im.key = diff_picture_key(p, fi, side)
	im.patch_id, im.strict = p.pictures.id, p.pictures.version.id != {}
	a := runtime.heap_allocator()
	im.top, im.rel, im.rev = strings.clone(im.top, a), strings.clone(im.rel, a), strings.clone(im.rev, a)
}

Diff_Picture_Cache :: struct {
	slots: [20]Diff_Picture,
	clock: u64,
	busy: int,
	drawn: bool,
	// Quit can race a background write. Once closing, no file may be created.
	mu: sync.Mutex,
	closing: bool,
}

g_diff_pictures: ^Diff_Picture_Cache
@(private = "file") g_diff_picture_id: u64

diff_picture_load :: proc(im: ^Diff_Picture, cache: ^Diff_Picture_Cache) -> Diff_Picture_Error {
	body, err := diff_picture_read(im)
	if err != .None do return err
	w, h, valid, _ := wn_image_dims(transmute([]u8)body)
	if w > 16384 || h > 16384 || w*h > DIFF_PICTURE_PIXELS do return .Large
	if !valid do return .Invalid
	im.w, im.h, im.bytes = w, h, len(body)

	// A unique, owner-only copy prevents stale atlas keys after an edit and
	// keeps the exact bytes that passed the caps available to zoom and drag.
	dir, de := os.temp_directory(context.temp_allocator)
	if de != nil do return .Unreadable
	nonce: [16]u8
	crypto.rand_bytes(nonce[:])
	token := remote_hex(nonce[:], context.temp_allocator)
	folder := fmt.tprintf("%s/diri-picture-%s", strings.trim_right(dir, "/\\"), token)
	// Give the zoom title and a dragged copy the original file name.
	name := im.rel[strings.last_index_byte(im.rel, '/')+1:]
	path := fmt.tprintf("%s/%s", folder, name)
	if len(path) >= 512 do return .Unreadable
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	if cache.closing || os.make_directory(folder, {.Read_User, .Write_User, .Execute_User}) != nil do return .Unreadable
	if os.write_entire_file(path, body, {.Read_User, .Write_User}) != nil {
		diff_picture_remove(path)
		return .Unreadable
	}
	im.path = strings.clone(path, runtime.heap_allocator())
	return .None
}

@(private = "file")
diff_picture_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	im := (^Diff_Picture)(ctx)
	im.err = diff_picture_load(im, g_diff_pictures)
	sync.atomic_store(&im.ready, true)
	diri_os_request_render()
}

// Only the frame thread touches the LRU or retires a slot. The worker
// publishes its final write before waking the window.
diff_picture_collect :: proc(c: ^Diff_Picture_Cache) {
	if c.busy == 0 do return
	for &im in c.slots {
		if im.busy && sync.atomic_load(&im.ready) {
			im.busy = false
			c.busy -= 1
		}
	}
}

diff_picture_remove :: proc(path: string) {
	if path == "" do return
	_ = os.remove(path)
	_ = os.remove(path[:strings.last_index_byte(path, '/')])
}

diff_picture_drop :: proc(im: ^Diff_Picture) {
	diff_picture_remove(im.path)
	a := runtime.heap_allocator()
	delete(im.top, a)
	delete(im.rel, a)
	delete(im.rev, a)
	delete(im.path, a)
	im^ = {}
}

diff_picture_shutdown :: proc() {
	c := g_diff_pictures
	if c == nil do return
	sync.mutex_lock(&c.mu)
	c.closing = true
	for &im in c.slots {
		if im.busy {
			diff_picture_remove(im.path)
		} else do diff_picture_drop(&im)
	}
	sync.mutex_unlock(&c.mu)
	if c.busy == 0 {
		free(c, runtime.heap_allocator())
		g_diff_pictures = nil
	}
}

// zoom_frame runs even when Changes isn't drawn. Scrolling on to text keeps the
// snapshots; they go with the pane, after the closing flight.
diff_picture_end_frame :: proc() {
	c := g_diff_pictures
	if c == nil do return
	if !c.drawn do diff_picture_collect(c)
	if !c.drawn && c.busy == 0 && !(g_zoom.active && g_zoom.key & ZOOM_KEY_KIND == ZOOM_KEY_DIFF) && !diff_view_is_open(&g_app) {
		diff_picture_shutdown()
		return
	}
	c.drawn = false
}

// The file to drag, copy or open for a snapshot, which goes away with the pane: the one in the work
// tree while it is still what is shown, else a copy kept where pasted pictures are.
diff_picture_out :: proc(path: string) -> string {
	c := g_diff_pictures
	if c == nil do return path
	for &im in c.slots {
		if im.busy || im.path == "" || im.path != path do continue
		if im.rev == "" {
			if v, ok := changes_file_version(im.top, im.rel); ok && v.id != {} && v == im.seen do return fmt.tprintf("%s/%s", im.top, im.rel)
		}
		cut := strings.last_index_byte(path, '/')
		folder := fmt.tprintf("%s/pasted-images/%s", diri_data_dir(context.temp_allocator), path[max(0, cut-12):cut])
		out := fmt.tprintf("%s%s", folder, path[cut:])
		if os.exists(out) do return out
		_ = os.make_directory_all(folder)
		return os.copy_file(out, path) == nil ? out : path
	}
	return path
}

diff_picture_get :: proc(p: ^Diff_Patch, fi: i32, side: int) -> ^Diff_Picture {
	if g_diff_pictures == nil do g_diff_pictures = new(Diff_Picture_Cache, runtime.heap_allocator())
	c := g_diff_pictures
	if !c.drawn do diff_picture_collect(c)
	c.drawn = true
	c.clock += 1
	if p.pictures.id == 0 {
		g_diff_picture_id += 1
		p.pictures.id = g_diff_picture_id
	}
	key := diff_picture_key(p, fi, side)
	victim: ^Diff_Picture
	for &im in c.slots {
		if im.top != "" && im.key == key {
			im.used = c.clock
			if im.busy do return nil
			if im.err != .Unreadable || im.patch_id == p.pictures.id do return &im
			victim = &im // a refresh tries again
			break
		}
		if im.busy || g_zoom.active && im.path == g_zoom.path do continue
		if victim == nil || im.used < victim.used do victim = &im
	}
	// No queue of offscreen work after a fling. Completions wake the view
	// and the next frame asks again for just the rows still on screen.
	if c.busy >= 2 || victim == nil do return nil
	diff_picture_drop(victim)
	diff_picture_source(victim, p, fi, side)
	victim.used, victim.busy = c.clock, true
	c.busy += 1
	diri_os_dispatch_async_bg(diff_picture_work, nil, victim)
	return nil
}

DIFF_PICTURE_H :: f32(218)
DIFF_PICTURE_SPLIT :: f32(480)

diff_picture_pair :: proc(status: Diff_File_Status) -> bool {
	return status != .Added && status != .Deleted
}

diff_picture_height :: proc(status: Diff_File_Status, width: f32) -> f32 {
	return diff_picture_pair(status) && width < DIFF_PICTURE_SPLIT ? 2*DIFF_PICTURE_H : DIFF_PICTURE_H
}

// Each slot is fixed before any bytes arrive. Fit one common bounding box,
// even for a portrait next to a landscape, never stretching the smaller side.
diff_picture_layout :: proc(row: Rect, status: Diff_File_Status, images: [2]^Diff_Picture) -> (cells, rects: [2]Rect) {
	pair := diff_picture_pair(status)
	stack := pair && row.w < DIFF_PICTURE_SPLIT
	width := pair && !stack ? row.w/2 : row.w
	w, h := 1, 1
	for im in images {
		if im == nil || im.err != .None do continue
		w, h = max(w, im.w), max(h, im.h)
	}
	scale := min(2, max(1, width-32)/f32(w), (DIFF_PICTURE_H-54)/f32(h))
	for im, side in images {
		cell := Rect{row.x, row.y, width, DIFF_PICTURE_H}
		if pair && side == 1 {
			if stack do cell.y += cell.h
			else do cell.x += width
		}
		cells[side] = cell
		if im == nil do continue
		dw, dh := f32(im.w)*scale, f32(im.h)*scale
		rects[side] = {cell.x+(width-dw)/2, cell.y+14+(cell.h-54-dh)/2, dw, dh}
	}
	return
}

diff_picture_backdrop :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, alpha: f32 = 1) {
	draw_rect(dl, r, mix_rgb(th.surfaces[1], th.text, 0.06, alpha))
	tile := mix_rgb(th.surfaces[1], th.text, 0.17, alpha)
	step := max(f32(10), max(r.w, r.h)/40)
	for y, line := f32(0), 0; y < r.h; y, line = y+step, line+1 {
		for x := f32(line%2)*step; x < r.w; x += step*2 {
			draw_rect(dl, {r.x+x, r.y+y, min(step, r.w-x), min(step, r.h-y)}, tile)
		}
	}
}

diff_picture_draw :: proc(dl: ^Draw_List, th: ^Theme, p: ^Diff_Patch, fi: i32, row: Rect) {
	if row.w <= 0 || rect_intersect(dl.clip, row).h <= 0 do return
	status := p.files[fi].status
	first, last := int(status == .Added), int(status != .Deleted)
	images: [2]^Diff_Picture
	for side in first ..= last do images[side] = diff_picture_get(p, fi, side)
	// Sizes come from the decoded pictures: a photo's file can hold it lying on its side. Wait for
	// both so the first one never changes scale.
	shown: [2]^Diff_Picture
	errs: [2]Diff_Picture_Error
	uv: [2][4]f32
	waiting := false
	for side in first ..= last {
		im := images[side]
		if im == nil {
			waiting = true
			continue
		}
		if errs[side] = im.err; im.err != .None do continue
		w, h: f32
		q := &uv[side]
		switch diri_os_image_slot(strings.clone_to_cstring(im.path, context.temp_allocator), &w, &h, &q[0], &q[1], &q[2], &q[3]) {
		case 1:
			im.w, im.h = int(w), int(h)
			shown[side] = im
		case -1: errs[side] = .Invalid
		case:    waiting = true
		}
	}
	cells, rects := diff_picture_layout(row, status, shown)
	for side in first ..= last {
		im, cell, r, q := shown[side], cells[side], rects[side], uv[side]
		if rect_intersect(dl.clip, cell).h <= 0 do continue
		label := ""
		if first != last do label = side == 0 ? "Old  ·  " : "New  ·  "
		if waiting || im == nil {
			draw_text_center(dl, fmt.tprintf("%s%s", label, diff_picture_message(errs[side])), cell, 12, th.text_muted)
			continue
		}
		diff_picture_backdrop(dl, th, r)
		if !zoom_thumb(dl, r, im.path, ZOOM_KEY_DIFF | u64(fi)*2 | u64(side), false, 0) {
			draw_image_rect(dl, r, q[0], q[1], q[2], q[3], 0)
		}
		size := paste_format_size(im.bytes)
		if im.bytes >= 1024 && im.bytes < 1<<20 do size = fmt.tprintf("%.1f KB", f64(im.bytes)/1024)
		draw_text_center(dl, fmt.tprintf("%s%d × %d  ·  %s", label, im.w, im.h, size), {cell.x, cell.y+cell.h-36, cell.w, 28}, 12, th.text_secondary)
	}
}

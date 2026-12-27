package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// What's New: the release notes of every Diri 2 release, newest first, in one scrolling sheet.
// Opened from the "Updated to …" note (update_ready.odin, scrolled to that version), Help › What's
// New, the command palette, and Settings › General.
//
// The notes are the GitHub releases tagged odin-vX.Y.Z, fetched off the main thread and kept under
// <data dir>/whats-new: releases.json (the notes), images.json and img/ (their pictures), so the
// sheet opens at once and works offline after the first fetch. A fetch sends the request and
// nothing else. A GIF plays where the platform can decode its frames (macOS); elsewhere, and with
// Reduce Motion, it shows its first frame.

WN_API_URL :: "https://api.github.com/repos/cristicretu/diri/releases?per_page=30"
WN_PAGE_URL :: "https://github.com/cristicretu/diri/releases"
WN_TAG_PREFIX :: "odin-v"
WN_MAX_RELEASES :: 12
WN_MAX_IMAGES :: 24
WN_IMAGE_MAX_BYTES :: 12 << 20
WN_REFETCH_AFTER :: i64(30 * 60) // seconds: a newer fetch than this is used as it is
WN_MAX_FRAMES :: 600

WN_W :: f32(640) // the sheet, at most
WN_PAD :: f32(28)
WN_HEAD_H :: f32(56)
WN_IMG_MAX_H :: f32(420)
WN_GAP :: f32(40) // between releases

Wn_Release :: struct {
	version: string, // "2.0.4"
	date:    string, // "2026-12-13"
	url:     string, // its page on GitHub
	body:    string, // Markdown
}

Wn_Image :: struct {
	url:  string,
	file: string, // in <dir>/img
	w, h: int,    // pixels
	webp: bool,   // Linux and Windows can't draw it: a link there
}

Wn_Seg_Kind :: enum u8 {
	Text,
	Image,
}

// A release body is Markdown with pictures on lines of their own: runs of text, and pictures.
Wn_Seg :: struct {
	kind: Wn_Seg_Kind,
	text: string, // Markdown, or the picture's alt text
	url:  string,
}

Wn_View :: enum u8 {
	Loading, // nothing kept yet, and a fetch is under way
	Offline, // nothing kept, and the fetch failed
	Notes,
}

Wn_Anim :: struct {
	path: string,
	t0:   f64,
}

Whats_New :: struct {
	open:       bool,
	want:       [32]u8, // version to open at
	want_len:   int,
	want_seek:  bool, // scroll to it once it's laid out
	scroll:     f32,
	content_h:  f32,
	scale:      Spring,
	reduce:     bool,

	// What's kept
	dir:        string, // "" = <data dir>/whats-new
	loaded:     bool,   // the disk copy was read
	arena:      ^virtual.Arena,
	releases:   []Wn_Release,
	fetched:    i64, // unix seconds
	img_arena:  ^virtual.Arena,
	images:     []Wn_Image,
	gen:        int, // bumped whenever either changes

	// Fetching
	busy:       bool,
	failed:     bool,
	tried:      bool, // this launch
	forced:     bool, // a fetch for a version the copy didn't have, once a launch

	// Layout of the last width
	lay_w:      f32,
	lay_gen:    int,
	lay_loc:    Locale,
	lay_busy:   bool,
	lay_fonts:  u32, // text_fonts_gen
	tops:       [dynamic]f32, // each release's y in the column
	heights:    [dynamic]f32,

	// Hits, from the last frame
	panel:      Rect,
	vp:         Rect,
	close_r:    Rect,
	page_r:     Rect,
	anim:       [8]Wn_Anim,
	anim_n:     int,
	win_w:      f32,
	win_h:      f32,
}

g_wn: Whats_New
g_wn_wi: Words_Interact // the links in the notes
g_wn_clock: f64 = -1 // headless renders drive the clock
g_wn_no_fetch: bool // headless renders: what's kept, never the network

whats_new_is_open :: proc() -> bool {return g_wn.open}

// ── Release list ─────────────────────────────────────────────────────────────

// "odin-v2.0.4" -> "2.0.4". Betas and other tags are not releases people get.
wn_version_of_tag :: proc(tag: string) -> (string, bool) {
	if !strings.has_prefix(tag, WN_TAG_PREFIX) do return "", false
	v := tag[len(WN_TAG_PREFIX):]
	parts := 0
	digits := 0
	for i in 0 ..< len(v) {
		c := v[i]
		switch {
		case c >= '0' && c <= '9':
			digits += 1
		case c == '.' && digits > 0:
			parts += 1
			digits = 0
		case:
			return "", false
		}
	}
	if parts != 2 || digits == 0 do return "", false
	return v, true
}

// Newer first. "2.0.10" > "2.0.9".
wn_version_less :: proc(a, b: string) -> bool {
	pa, pb := strings.split(a, ".", context.temp_allocator), strings.split(b, ".", context.temp_allocator)
	for i in 0 ..< max(len(pa), len(pb)) {
		x := i < len(pa) ? strconv.parse_int(pa[i]) or_else 0 : 0
		y := i < len(pb) ? strconv.parse_int(pb[i]) or_else 0 : 0
		if x != y do return x < y
	}
	return false
}

// The GitHub API's list of releases: odin-vX.Y.Z, not drafts, newest first, at most WN_MAX_RELEASES.
wn_parse_api :: proc(data: []u8, allocator := context.allocator) -> (out: [dynamic]Wn_Release, ok: bool) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	arr, is_arr := v.(json.Array)
	if !is_arr do return
	out = make([dynamic]Wn_Release, allocator)
	for item in arr {
		o, is_obj := item.(json.Object)
		if !is_obj || json_obj_bool(o, "draft", false) do continue
		ver, vok := wn_version_of_tag(json_obj_str(o, "tag_name", ""))
		if !vok do continue
		dup := false
		for r in out do dup ||= r.version == ver
		if dup do continue
		pub := json_obj_str(o, "published_at", "")
		append(&out, Wn_Release{
			version = strings.clone(ver, allocator),
			date    = strings.clone(pub[:min(10, len(pub))], allocator),
			url     = strings.clone(json_obj_str(o, "html_url", ""), allocator),
			body    = strings.clone(strings.trim_space(json_obj_str(o, "body", "")), allocator),
		})
	}
	wn_sort(out[:])
	if len(out) > WN_MAX_RELEASES do resize(&out, WN_MAX_RELEASES)
	return out, true
}

wn_sort :: proc(rels: []Wn_Release) {
	slice.sort_by(rels, proc(a, b: Wn_Release) -> bool {return wn_version_less(b.version, a.version)})
}

// ── What's kept on disk ──────────────────────────────────────────────────────

wn_dir :: proc() -> string {
	if len(g_wn.dir) > 0 do return g_wn.dir
	return fmt.tprintf("%s/whats-new", diri_ensure_data_dir())
}

wn_write_atomic :: proc(path, data: string) -> bool {
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)data) != nil do return false
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

wn_mkdirs :: proc(dir: string) {
	diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	diri_posix_mkdir_0700(strings.clone_to_cstring(fmt.tprintf("%s/img", dir), context.temp_allocator))
}

// releases.json: {"fetched":1796900000,"releases":[{"version","date","url","body"}]}
wn_cache_write :: proc(dir: string, fetched: i64, rels: []Wn_Release) -> bool {
	wn_mkdirs(dir)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"fetched":%d,"releases":[`, fetched)
	for r, i in rels {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"version":`)
		json_write_str(&sb, r.version)
		strings.write_string(&sb, `,"date":`)
		json_write_str(&sb, r.date)
		strings.write_string(&sb, `,"url":`)
		json_write_str(&sb, r.url)
		strings.write_string(&sb, `,"body":`)
		json_write_str(&sb, r.body)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return wn_write_atomic(fmt.tprintf("%s/releases.json", dir), strings.to_string(sb))
}

wn_cache_read :: proc(dir: string, allocator := context.allocator) -> (rels: [dynamic]Wn_Release, fetched: i64, ok: bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/releases.json", dir), context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	o, is_obj := v.(json.Object)
	if !is_obj do return
	arr, is_arr := o["releases"].(json.Array)
	if !is_arr do return
	rels = make([dynamic]Wn_Release, allocator)
	for item in arr {
		r, rok := item.(json.Object)
		if !rok do continue
		ver := json_obj_str(r, "version", "")
		if _, vok := wn_version_of_tag(fmt.tprintf("%s%s", WN_TAG_PREFIX, ver)); !vok do continue
		append(&rels, Wn_Release{
			version = strings.clone(ver, allocator),
			date    = strings.clone(json_obj_str(r, "date", ""), allocator),
			url     = strings.clone(json_obj_str(r, "url", ""), allocator),
			body    = strings.clone(json_obj_str(r, "body", ""), allocator),
		})
	}
	wn_sort(rels[:])
	return rels, json_obj_i64(o, "fetched", 0), true
}

// images.json: [{"url","file","w","h"}]
wn_images_write :: proc(dir: string, imgs: []Wn_Image) -> bool {
	wn_mkdirs(dir)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '[')
	for m, i in imgs {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"url":`)
		json_write_str(&sb, m.url)
		strings.write_string(&sb, `,"file":`)
		json_write_str(&sb, m.file)
		fmt.sbprintf(&sb, `,"w":%d,"h":%d,"webp":%v}}`, m.w, m.h, m.webp)
	}
	strings.write_byte(&sb, ']')
	return wn_write_atomic(fmt.tprintf("%s/images.json", dir), strings.to_string(sb))
}

wn_images_read :: proc(dir: string, allocator := context.allocator) -> (imgs: [dynamic]Wn_Image, ok: bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/images.json", dir), context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	arr, is_arr := v.(json.Array)
	if !is_arr do return
	imgs = make([dynamic]Wn_Image, allocator)
	for item in arr {
		o, oo := item.(json.Object)
		if !oo do continue
		file := json_obj_str(o, "file", "")
		if !wn_file_name_ok(file) do continue
		append(&imgs, Wn_Image{
			url  = strings.clone(json_obj_str(o, "url", ""), allocator),
			file = strings.clone(file, allocator),
			w    = int(json_obj_i64(o, "w", 0)),
			h    = int(json_obj_i64(o, "h", 0)),
			webp = json_obj_bool(o, "webp", false),
		})
	}
	return imgs, true
}

// A picture's file: its URL's hash, so the same URL lands in the same file.
wn_file_for :: proc(url: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%016x", hash.fnv64a(transmute([]u8)url), allocator = allocator)
}

@(private = "file")
wn_file_name_ok :: proc(name: string) -> bool {
	if len(name) != 16 do return false
	for c in transmute([]u8)name do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// Size in pixels from the first bytes of a PNG, GIF, JPEG or WebP. Anything else isn't a picture.
wn_image_dims :: proc(d: []u8) -> (w, h: int, ok: bool, webp: bool) {
	be16 :: proc(d: []u8, i: int) -> int {return int(d[i]) << 8 | int(d[i + 1])}
	le16 :: proc(d: []u8, i: int) -> int {return int(d[i]) | int(d[i + 1]) << 8}
	be32 :: proc(d: []u8, i: int) -> int {return int(d[i]) << 24 | int(d[i + 1]) << 16 | int(d[i + 2]) << 8 | int(d[i + 3])}
	n := len(d)
	switch {
	case n >= 24 && string(d[1:4]) == "PNG" && d[0] == 0x89:
		w, h = be32(d, 16), be32(d, 20)
	case n >= 10 && (string(d[:6]) == "GIF87a" || string(d[:6]) == "GIF89a"):
		w, h = le16(d, 6), le16(d, 8)
	case n >= 30 && string(d[:4]) == "RIFF" && string(d[8:12]) == "WEBP":
		webp = true
		switch string(d[12:16]) {
		case "VP8 ":
			w, h = le16(d, 26) & 0x3FFF, le16(d, 28) & 0x3FFF
		case "VP8L":
			if n < 25 do return
			b := u32(d[21]) | u32(d[22]) << 8 | u32(d[23]) << 16 | u32(d[24]) << 24
			w, h = int(b & 0x3FFF) + 1, int((b >> 14) & 0x3FFF) + 1
		case "VP8X":
			w = (int(d[24]) | int(d[25]) << 8 | int(d[26]) << 16) + 1
			h = (int(d[27]) | int(d[28]) << 8 | int(d[29]) << 16) + 1
		}
	case n >= 4 && d[0] == 0xFF && d[1] == 0xD8:
		i := 2
		for i + 9 < n {
			if d[i] != 0xFF {
				i += 1
				continue
			}
			m := d[i + 1]
			if m == 0xD8 || m == 0x01 || (m >= 0xD0 && m <= 0xD7) || m == 0xFF {
				i += m == 0xFF ? 1 : 2
				continue
			}
			if (m >= 0xC0 && m <= 0xCF) && m != 0xC4 && m != 0xC8 && m != 0xCC {
				h, w = be16(d, i + 5), be16(d, i + 7)
				break
			}
			i += 2 + be16(d, i + 2)
		}
	}
	ok = w > 0 && h > 0 && w <= 16384 && h <= 16384
	return
}

// ── Markdown into text and pictures ──────────────────────────────────────────

// `![alt](url)` or `![alt](url "title")` alone on a line.
wn_image_line :: proc(line: string) -> (alt, url: string, ok: bool) {
	s := strings.trim_space(line)
	if !strings.has_prefix(s, "![") || !strings.has_suffix(s, ")") do return
	mid := strings.index(s, "](")
	if mid < 0 do return
	alt = s[2:mid]
	url = strings.trim_space(s[mid + 2:len(s) - 1])
	if sp := strings.index_byte(url, ' '); sp >= 0 do url = url[:sp]
	url = strings.trim(url, "<>")
	ok = len(url) > 0
	return
}

wn_segments :: proc(body: string, allocator := context.temp_allocator) -> [dynamic]Wn_Seg {
	out := make([dynamic]Wn_Seg, allocator)
	start := 0 // of the text run under way
	at := 0
	flush :: proc(out: ^[dynamic]Wn_Seg, s: string) {
		t := strings.trim(s, "\r\n \t")
		if len(t) > 0 do append(out, Wn_Seg{kind = .Text, text = t})
	}
	for at < len(body) {
		nl := strings.index_byte(body[at:], '\n')
		end := nl < 0 ? len(body) : at + nl
		line := strings.trim_right(body[at:end], "\r")
		if alt, url, ok := wn_image_line(line); ok {
			flush(&out, body[start:at])
			append(&out, Wn_Seg{kind = .Image, text = alt, url = url})
			start = min(len(body), end + 1)
		}
		at = end + 1
	}
	if start < len(body) do flush(&out, body[start:])
	return out
}

// Every picture in these notes, newest release first, once each, https only.
wn_image_urls :: proc(rels: []Wn_Release, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	for r in rels {
		for s in wn_segments(r.body) {
			if s.kind != .Image || !strings.has_prefix(s.url, "https://") do continue
			if slice.contains(out[:], s.url) do continue
			if len(out) >= WN_MAX_IMAGES do return out
			append(&out, strings.clone(s.url, allocator))
		}
	}
	return out
}

wn_view :: proc(have: int, busy, failed: bool) -> Wn_View {
	if have > 0 do return .Notes
	if failed && !busy do return .Offline
	return .Loading
}

// The page offered when nothing can be shown.
wn_page_url :: proc(want: string) -> string {
	if len(want) == 0 do return WN_PAGE_URL
	return fmt.tprintf("%s/tag/%s%s", WN_PAGE_URL, WN_TAG_PREFIX, want)
}

WN_MONTHS_EN := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
WN_MONTHS_ES := [12]string{"enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"}

// "2026-12-13" -> "December 13, 2026".
wn_date_label :: proc(loc: Locale, date: string) -> string {
	if len(date) < 10 do return date
	y, yok := strconv.parse_int(date[0:4])
	m, mok := strconv.parse_int(date[5:7])
	d, dok := strconv.parse_int(date[8:10])
	if !yok || !mok || !dok || m < 1 || m > 12 do return date
	switch loc {
	case .EN:
		return fmt.tprintf("%s %d, %d", WN_MONTHS_EN[m - 1], d, y)
	case .ES:
		return fmt.tprintf("%d de %s de %d", d, WN_MONTHS_ES[m - 1], y)
	case .ZH, .JA:
		return fmt.tprintf("%d年%d月%d日", y, m, d)
	case .KO:
		return fmt.tprintf("%d년 %d월 %d일", y, m, d)
	}
	return date
}

// ── Keeping the copy current ─────────────────────────────────────────────────

@(private = "file")
wn_arena_new :: proc() -> ^virtual.Arena {
	a := new(virtual.Arena)
	_ = virtual.arena_init_growing(a)
	return a
}

@(private = "file")
wn_arena_free :: proc(a: ^virtual.Arena) {
	if a == nil do return
	virtual.arena_destroy(a)
	free(a)
}

wn_load_disk :: proc() {
	if g_wn.loaded do return
	g_wn.loaded = true
	dir := wn_dir()
	a := wn_arena_new()
	al := virtual.arena_allocator(a)
	if rels, fetched, ok := wn_cache_read(dir, al); ok && len(rels) > 0 {
		wn_arena_free(g_wn.arena)
		g_wn.arena, g_wn.releases, g_wn.fetched = a, rels[:], fetched
		g_wn.gen += 1
	} else {
		wn_arena_free(a)
	}
	b := wn_arena_new()
	if imgs, ok := wn_images_read(dir, virtual.arena_allocator(b)); ok {
		wn_arena_free(g_wn.img_arena)
		g_wn.img_arena, g_wn.images = b, imgs[:]
		g_wn.gen += 1
	} else {
		wn_arena_free(b)
	}
}

Wn_Job :: struct {
	dir:      string,
	arena:    ^virtual.Arena,
	releases: [dynamic]Wn_Release,
	ok:       bool,
	now:      i64,
	urls:     [dynamic]string,
	images:   [dynamic]Wn_Image,
}

@(private = "file")
g_wn_job: Wn_Job

wn_http_get :: proc(url: string, accept: string) -> (body: string, ok: bool) {
	resp := mcpx_http("GET", url, {fmt.tprintf("Accept: %s", accept)}, "", 20)
	delete(resp.headers)
	if resp.status != 200 {
		delete(resp.body)
		return "", false
	}
	return resp.body, true
}

// Starts a fetch unless one runs, or the copy is recent and has what's wanted.
whats_new_fetch :: proc(force := false) {
	when ODIN_TEST do return // tests never reach the network
	if g_wn.busy || g_wn_no_fetch do return
	if !force && g_wn.tried && !g_wn.failed do return
	if !force && len(g_wn.releases) > 0 && diri_now_unix() - g_wn.fetched < WN_REFETCH_AFTER {
		wn_fetch_images() // a picture may still be missing
		return
	}
	g_wn.busy, g_wn.tried = true, true
	g_wn_job = {dir = strings.clone(wn_dir()), arena = wn_arena_new()}
	diri_os_dispatch_async_bg(wn_list_work, wn_list_done, nil)
}

@(private = "file")
wn_list_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_wn_job
	j.now = diri_now_unix()
	body, ok := wn_http_get(WN_API_URL, "application/vnd.github+json")
	defer delete(body)
	if !ok do return
	j.releases, j.ok = wn_parse_api(transmute([]u8)body, virtual.arena_allocator(j.arena))
	if j.ok && len(j.releases) > 0 do _ = wn_cache_write(j.dir, j.now, j.releases[:])
}

@(private = "file")
wn_list_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_wn_job
	if j.ok && len(j.releases) > 0 {
		wn_arena_free(g_wn.arena)
		g_wn.arena, g_wn.releases, g_wn.fetched = j.arena, j.releases[:], j.now
		g_wn.gen += 1
		g_wn.failed = false
		if g_wn.open && g_wn.want_len > 0 do g_wn.want_seek = true
	} else {
		wn_arena_free(j.arena)
		g_wn.failed = true
	}
	delete(j.dir)
	g_wn_job = {}
	g_wn.busy = false
	wn_fetch_images()
	diri_os_request_render()
}

// Downloads the pictures the notes have and the copy doesn't, and drops the ones they no longer have.
@(private = "file")
wn_fetch_images :: proc() {
	if g_wn.busy || len(g_wn.releases) == 0 do return
	urls := wn_image_urls(g_wn.releases)
	missing := false
	for u in urls {
		found := false
		for m in g_wn.images do found ||= m.url == u
		missing ||= !found
	}
	if !missing && len(urls) == len(g_wn.images) do return
	if g_wn.failed && !missing do return
	g_wn.busy = true
	g_wn_job = {dir = strings.clone(wn_dir()), arena = wn_arena_new()}
	al := virtual.arena_allocator(g_wn_job.arena)
	g_wn_job.urls = make([dynamic]string, al)
	for u in urls do append(&g_wn_job.urls, strings.clone(u, al))
	diri_os_dispatch_async_bg(wn_images_work, wn_images_done, nil)
}

@(private = "file")
wn_images_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_wn_job
	j.images = wn_sync_images(j.dir, j.urls[:], wn_download, virtual.arena_allocator(j.arena))
	j.ok = true
}

wn_download :: proc(url: string) -> (string, bool) {return wn_http_get(url, "image/png,image/gif,image/webp,image/jpeg,*/*;q=0.5")}

// One pass over the pictures: kept files are read for their size, the rest fetched with `get`,
// files no URL needs removed, and images.json written. Returns the table.
wn_sync_images :: proc(dir: string, urls: []string, get: proc(url: string) -> (string, bool), allocator: runtime.Allocator) -> [dynamic]Wn_Image {
	wn_mkdirs(dir)
	out := make([dynamic]Wn_Image, allocator)
	for u in urls {
		file := wn_file_for(u)
		path := fmt.tprintf("%s/img/%s", dir, file)
		w, h: int
		ok, webp: bool
		if data, err := os.read_entire_file_from_path(path, context.temp_allocator); err == nil {
			w, h, ok, webp = wn_image_dims(data)
		}
		if !ok {
			body, got := get(u)
			if got && len(body) <= WN_IMAGE_MAX_BYTES {
				w, h, ok, webp = wn_image_dims(transmute([]u8)body)
				ok = ok && wn_write_atomic(path, body)
			}
			delete(body)
		}
		if ok do append(&out, Wn_Image{url = strings.clone(u, allocator), file = strings.clone(file, allocator), w = w, h = h, webp = webp})
	}
	if fis, err := os.read_all_directory_by_path(fmt.tprintf("%s/img", dir), context.temp_allocator); err == nil {
		for fi in fis {
			keep := false
			for m in out do keep ||= m.file == fi.name
			if !keep do _ = os.remove(fmt.tprintf("%s/img/%s", dir, fi.name))
		}
	}
	_ = wn_images_write(dir, out[:])
	return out
}

@(private = "file")
wn_images_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_wn_job
	wn_arena_free(g_wn.img_arena)
	g_wn.img_arena, g_wn.images = j.arena, j.images[:]
	g_wn.gen += 1
	delete(j.dir)
	g_wn_job = {}
	g_wn.busy = false
	diri_os_request_render()
}

// After an update the notes are fetched while "Updated" is up, so a click finds them there.
whats_new_prefetch :: proc() {
	wn_load_disk()
	whats_new_fetch()
}

// ── Open and close ───────────────────────────────────────────────────────────

// Opens at `version` ("2.0.4" or "v2.0.4"; "" = the newest).
whats_new_open :: proc(app: ^App_State, version := "", keep_overlays := false) {
	if !keep_overlays do for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	if history_is_open() do history_close()
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	wn_load_disk()
	v := strings.trim_prefix(strings.trim_space(version), "v")
	g_wn.want_len = copy(g_wn.want[:], v)
	g_wn.want_seek = true
	g_wn.scroll = 0
	g_wn.open = true
	g_wn.reduce = g_wn_clock < 0 && diri_os_reduce_motion()
	g_wn.scale = spring_init(g_wn.reduce ? 1 : 0.968)
	g_wn.scale.target = 1
	g_wn.anim_n = 0
	have := len(v) == 0
	for r in g_wn.releases do have ||= r.version == v
	if !have && !g_wn.forced { // a version the copy doesn't have yet: ask again, once a launch
		g_wn.forced = true
		whats_new_fetch(force = true)
	} else {
		whats_new_fetch()
	}
}

whats_new_close :: proc() {
	g_wn.open = false
	g_wn.anim_n = 0
}

// ── Layout ───────────────────────────────────────────────────────────────────

wn_geom :: proc(width, height: f32) -> (panel, vp: Rect) {
	w := min(width - 48, WN_W)
	top := max(40, height * 0.08)
	h := max(160, height - top * 2)
	panel = Rect{(width - w) * 0.5, top, w, h}
	vp = Rect{panel.x, panel.y + WN_HEAD_H, panel.w, panel.h - WN_HEAD_H}
	return
}

wn_image_for :: proc(url: string) -> ^Wn_Image {
	for &m in g_wn.images do if m.url == url do return &m
	return nil
}

// Where a picture of w x h pixels goes in a column `col` wide: the column's width at most (its own
// if smaller), WN_IMG_MAX_H high at most, aspect kept.
wn_image_size :: proc(w, h: int, col: f32) -> (dw, dh: f32) {
	if w <= 0 || h <= 0 do return col, col * 0.625
	dw = min(col, f32(w))
	dh = dw * f32(h) / f32(w)
	if dh > WN_IMG_MAX_H {
		dh = WN_IMG_MAX_H
		dw = dh * f32(w) / f32(h)
	}
	return
}

WN_HDR_H :: f32(30)

// One release: its version and date, then its notes. `dl` nil measures. Returns its height.
wn_release_draw :: proc(dl: ^Draw_List, app: ^App_State, r: ^Wn_Release, idx: int, x, y, w: f32, th: ^Theme, mx, my: f32) -> f32 {
	loc := app.locale
	sm := size_metrics(.Default)
	cy := y
	if dl != nil {
		hr := Rect{x, cy, w, WN_HDR_H}
		vw := draw_text_ellipsized(dl, r.version, x, hr, w, 19.0, th.text, .Semibold)
		date := wn_date_label(loc, r.date)
		if len(date) > 0 do draw_text_ellipsized(dl, date, x + vw + 10, Rect{x + vw + 10, cy + 1.5, w - vw - 10, WN_HDR_H}, w - vw - 10, 13.0, th.text_muted)
	}
	cy += WN_HDR_H + 12
	first := true
	for s, si in wn_segments(r.body) {
		switch s.kind {
		case .Text:
			h := words_layout_or_draw_whole(dl, s.text, false, x, cy, w, sm, th, false, "", "", mx, my, false, dl != nil ? &g_wn_wi : nil, nil, first)
			cy += h
		case .Image:
			cy += wn_picture_draw(dl, app, s, u64(idx) << 16 | u64(si), x, cy, w, th)
		}
		first = false
	}
	return cy - y
}

// A picture from the notes, kept or not. Returns the height it takes.
@(private = "file")
wn_picture_draw :: proc(dl: ^Draw_List, app: ^App_State, s: Wn_Seg, key: u64, x, y, col: f32, th: ^Theme) -> f32 {
	m := wn_image_for(s.url)
	link_card :: proc(dl: ^Draw_List, s: Wn_Seg, x, y, col: f32, th: ^Theme, loading: bool) -> f32 {
		h: f32 = 40
		if dl != nil {
			r := Rect{x, y, col, h}
			draw_rect(dl, r, th.hover_fill, 10.0)
			lbl := len(s.text) > 0 ? s.text : s.url
			draw_text_ellipsized(dl, lbl, x + 14, r, col - 28, 12.5, loading ? th.text_muted : theme_tok(th, .Link))
			if !loading do words_record_link(&g_wn_wi, r, s.url)
		}
		return h + 14
	}
	if m == nil {
		// Not kept: a box where it will be while it downloads, the link when it can't be.
		if g_wn.busy {
			dw, dh := wn_image_size(0, 0, col)
			if dl != nil do draw_rect(dl, Rect{x, y, dw, dh}, th.hover_fill, 10.0)
			return dh + 18
		}
		return link_card(dl, s, x, y, col, th, false)
	}
	when ODIN_OS != .Darwin {
		if m.webp do return link_card(dl, s, x, y, col, th, false)
	}
	dw, dh := wn_image_size(m.w, m.h, col)
	if dl == nil do return dh + 18
	path := fmt.tprintf("%s/img/%s", wn_dir(), m.file)
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	nw, nh, u0, v0, u1, v1: f32
	st := diri_os_image_slot(cp, &nw, &nh, &u0, &v0, &u1, &v1)
	ir := Rect{x, y, dw, dh}
	switch {
	case st == 1:
		wn_animate(cp, path)
		if !zoom_thumb(dl, ir, path, ZOOM_KEY_WHATS_NEW | key, false, 10) {
			draw_image_rect(dl, ir, u0, v0, u1, v1, 10.0, th.border, 1.0, 1.0)
		}
	case st == 0:
		draw_rect(dl, ir, th.hover_fill, 10.0)
	case: // a kind this system can't draw (WebP on Linux and Windows): the link instead
		return link_card(dl, s, x, y, col, th, false)
	}
	return dh + 18
}

// The frame a GIF is at now. It starts when first drawn after the sheet opens, and stays on its
// first frame with Reduce Motion. Asks for the next frame when it's due, not every frame.
@(private = "file")
wn_animate :: proc(cp: cstring, path: string) {
	delays: [WN_MAX_FRAMES]f32
	n := int(diri_os_image_frames(cp, raw_data(delays[:]), WN_MAX_FRAMES))
	if n < 2 do return
	if g_wn.reduce {
		_ = diri_os_image_show_frame(cp, 0)
		return
	}
	now := wn_now()
	a: ^Wn_Anim
	for &e in g_wn.anim[:g_wn.anim_n] do if e.path == path do a = &e
	if a == nil {
		if g_wn.anim_n >= len(g_wn.anim) do return
		a = &g_wn.anim[g_wn.anim_n]
		g_wn.anim_n += 1
		delete(a.path)
		a^ = {path = strings.clone(path), t0 = now}
	}
	idx, wait := wn_frame_at(delays[:min(n, WN_MAX_FRAMES)], f32(now - a.t0) * 1000)
	_ = diri_os_image_show_frame(cp, i32(idx))
	if g_wn_clock < 0 do diri_os_request_render_after(f64(max(wait, 8)))
}

// The frame showing `ms` into a loop of these delays, and how long until the next one.
wn_frame_at :: proc(delays: []f32, ms: f32) -> (idx: int, wait: f32) {
	total: f32
	for d in delays do total += d
	if total <= 0 || len(delays) == 0 do return 0, 100
	t := ms - f32(int(ms / total)) * total
	acc: f32
	for d, i in delays {
		acc += d
		if t < acc do return i, acc - t
	}
	return len(delays) - 1, 1
}

wn_now :: proc() -> f64 {return g_wn_clock >= 0 ? g_wn_clock : g_app.elapsed_sec}

// Each release's place in the column, again only when the width or the notes changed.
@(private = "file")
wn_layout :: proc(app: ^App_State, col: f32, th: ^Theme) {
	if g_wn.lay_w == col && g_wn.lay_gen == g_wn.gen && g_wn.lay_loc == app.locale && g_wn.lay_busy == g_wn.busy && g_wn.lay_fonts == text_fonts_gen() && len(g_wn.tops) == len(g_wn.releases) do return
	g_wn.lay_w, g_wn.lay_gen, g_wn.lay_loc, g_wn.lay_busy = col, g_wn.gen, app.locale, g_wn.busy
	g_wn.lay_fonts = text_fonts_gen()
	clear(&g_wn.tops)
	clear(&g_wn.heights)
	y: f32 = 20
	for &r, i in g_wn.releases {
		h := wn_release_draw(nil, app, &r, i, 0, 0, col, th, -1, -1)
		append(&g_wn.tops, y)
		append(&g_wn.heights, h)
		y += h + WN_GAP
	}
	g_wn.content_h = y - WN_GAP + 28
}

@(private = "file")
wn_clamp :: proc() {
	g_wn.scroll = clamp(g_wn.scroll, 0, max(0, g_wn.content_h - g_wn.vp.h))
}

// ── Drawing ──────────────────────────────────────────────────────────────────

whats_new_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height, dt: f32) -> (anim: bool) {
	if !g_wn.open do return false
	g_wn.win_w, g_wn.win_h = width, height
	if !g_wn.reduce do anim |= spring_step(&g_wn.scale, dt, 0.13)
	panel, vp := wn_geom(width, height)
	g_wn.panel, g_wn.vp = panel, vp
	col := vp.w - WN_PAD * 2
	wn_layout(app, col, th)
	if g_wn.want_seek && len(g_wn.releases) > 0 {
		g_wn.want_seek = false
		want := string(g_wn.want[:g_wn.want_len])
		for r, i in g_wn.releases do if r.version == want && i < len(g_wn.tops) do g_wn.scroll = g_wn.tops[i] - 20
	}
	wn_clamp()
	loc := app.locale
	covered := layer_blocked(app, .Whats_New)
	mx, my := layer_mouse(app, .Whats_New, app.mouse_x, app.mouse_y)

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	pr := rect_scale_center(panel, g_wn.scale.value)
	draw_surface(dl, pr, 5, 16.0, th, 3)
	old := clip_push(dl, pr)
	defer dl.clip = old
	if skin_has_dialog_header(th) {
		skin_draw_dialog_header(dl, pr, 54.0, th)
	}

	tr_ := Rect{panel.x + WN_PAD, panel.y + 14, panel.w - WN_PAD * 2 - 52, 28}
	skin_draw_etched_text(dl, tr(loc, .Whats_New), tr_.x, tr_, tr_.w, 16.0, th.text, theme_skin(th).etched_chrome_text ? .Semibold : .Medium, th)
	g_wn.close_r = Rect{panel.x + panel.w - 46, panel.y + 16, 30, 22}
	chov := rect_contains(g_wn.close_r, mx, my)
	if !skin_draw_dialog_close(dl, pr, g_wn.close_r, chov, th) {
		if !skin_draw_button(dl, g_wn.close_r, g_wn.close_r.h * 0.5, th, .Secondary, chov, false, -1.0) {
			draw_rect(dl, g_wn.close_r, chov ? th.active_fill : th.hover_fill, 11.0, th.border, 1.0)
		}
		draw_text_center(dl, "Esc", g_wn.close_r, 10.5, (chov || theme_skin(th).button_style != .Flat) ? th.text : th.text_muted, .Regular)
	}
	tip(g_wn.close_r, tr(loc, .Tip_Close), "Esc", 0, covered)
	if !skin_has_dialog_header(th) {
		draw_rect(dl, Rect{panel.x, vp.y - 1, panel.w, 1}, th.border)
	}

	words_interact_reset(&g_wn_wi, g_wn.scroll, vp)
	g_wn.page_r = {}
	switch wn_view(len(g_wn.releases), g_wn.busy || !g_wn.tried, g_wn.failed) {
	case .Loading:
		r := Rect{vp.x + WN_PAD, vp.y + 20, col, 24}
		draw_text_ellipsized(dl, tr(loc, .Whats_New_Loading), r.x, r, r.w, 13.0, th.text_muted)
		return anim
	case .Offline:
		r := Rect{vp.x + WN_PAD, vp.y + 20, col, 24}
		draw_text_ellipsized(dl, tr(loc, .Whats_New_Offline), r.x, r, r.w, 13.5, th.text_secondary)
		lbl := tr(loc, .Whats_New_Open_Page)
		g_wn.page_r = Rect{r.x, r.y + 28, measure_text(lbl, 13.5) + 2, 24}
		draw_text_ellipsized(dl, lbl, g_wn.page_r.x, g_wn.page_r, col, 13.5, theme_tok(th, .Link))
		return anim
	case .Notes:
	}

	list_clip := clip_push(dl, vp)
	defer dl.clip = list_clip
	fade := scroll_fade_push(dl, vp, g_wn.scroll, g_wn.content_h)
	defer dl.fade = fade
	for &r, i in g_wn.releases {
		if i >= len(g_wn.tops) do break
		y := vp.y + g_wn.tops[i] - g_wn.scroll
		if y > vp.y + vp.h || y + g_wn.heights[i] < vp.y do continue
		if i > 0 {
			if !skin_draw_groove(dl, vp.x + WN_PAD, y - WN_GAP * 0.5, col, th) {
				draw_rect(dl, Rect{vp.x + WN_PAD, y - WN_GAP * 0.5, col, 1}, th.border)
			}
		}
		_ = wn_release_draw(dl, app, &r, i, vp.x + WN_PAD, y, col, th, mx, my)
	}
	return anim
}

whats_new_cursor :: proc(app: ^App_State, x, y: f32) -> (Cursor_Kind, bool) {
	if !g_wn.open do return .Arrow, false
	if layer_blocked(app, .Whats_New) do return .Arrow, true
	if rect_contains(g_wn.close_r, x, y) || (g_wn.page_r.w > 0 && rect_contains(g_wn.page_r, x, y)) do return .Pointer, true
	if rect_contains(g_wn.vp, x, y) {
		for lk in g_wn_wi.links[:g_wn_wi.link_count] do if rect_contains(lk.r, x, y) do return .Pointer, true
		if t := zoom_thumb_at(x, y); t != nil && t.key & ZOOM_KEY_KIND == ZOOM_KEY_WHATS_NEW do return .Pointer, true
	}
	return .Arrow, true
}

// ── Events ───────────────────────────────────────────────────────────────────

// Modal while open: true for every event it takes.
whats_new_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !g_wn.open do return false
	line := f32(40)
	page := max(line, g_wn.vp.h - 60)
	#partial switch ev.kind {
	case .Key_Down:
		shift := (ev.mods & MOD_SHIFT) != 0
		#partial switch ev.key {
		case .Escape:
			whats_new_close()
		case .Up:
			g_wn.scroll -= line
		case .Down:
			g_wn.scroll += line
		case .Page_Up:
			g_wn.scroll -= page
		case .Page_Down:
			g_wn.scroll += page
		case .Space:
			g_wn.scroll += shift ? -page : page
		case .Home:
			g_wn.scroll = 0
		case .End:
			g_wn.scroll = g_wn.content_h
		case .W:
			if (ev.mods & MOD_CMD) != 0 do whats_new_close() // ⌘W closes the sheet, not the tab under it
		}
		wn_clamp()
		diri_os_request_render()
		return true
	case .Scroll:
		if rect_contains(g_wn.panel, ev.x, ev.y) {
			g_wn.scroll -= ev.dy
			wn_clamp()
		}
		return true
	case .Mouse_Move:
		app.mouse_x, app.mouse_y = ev.x, ev.y
		return true
	case .Mouse_Down:
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if !rect_contains(g_wn.panel, ev.x, ev.y) || rect_contains(g_wn.close_r, ev.x, ev.y) {
			whats_new_close()
			return true
		}
		if g_wn.page_r.w > 0 && rect_contains(g_wn.page_r, ev.x, ev.y) {
			open_clicked_link(wn_page_url(string(g_wn.want[:g_wn.want_len])), ev.mods)
			return true
		}
		if rect_contains(g_wn.vp, ev.x, ev.y) {
			for lk in g_wn_wi.links[:g_wn_wi.link_count] {
				if rect_contains(lk.r, ev.x, ev.y) && (strings.has_prefix(lk.url, "https://") || strings.has_prefix(lk.url, "http://")) {
					open_clicked_link(lk.url, ev.mods)
					break
				}
			}
		}
		return true
	case .Text, .IME_Marked, .Mouse_Up, .Right_Mouse_Down, .Middle_Click, .Drag_Update, .Drag_Leave, .Magnify:
		return true
	}
	return false
}

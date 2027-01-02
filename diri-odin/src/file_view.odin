package diri

// The Files side of the Changes pane (diff_view.odin, Diff_Mode.Files): every file of the work tree
// as a tree (files_tree.odin, after @pierre/trees), and the selected file in a code editor
// (file_doc.odin), Markdown formatted (file_reading.odin), a picture that zooms (pic_view.odin), or
// bytes for anything binary or too large. What opens elsewhere: file_open.odin. Links to `path:line` in chats and terminals open here (file_links.odin).
//
// Frames only read prebuilt state: the repository index and its tree are built on the background
// queue, tree rows are rebuilt on expand / collapse / filter, and the editor tokenizes just the
// lines on screen. Small files open synchronously so a click paints the file in the same frame.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

FV_ROW_H       :: f32(26)
FV_LINE_H      :: f32(20)
FV_TABS_H      :: f32(36)
FV_FILTER_H    :: f32(34)
FV_INDENT      :: f32(12)
FV_TEXT_PAD    :: f32(6)
FV_SYNC_BYTES  :: 512 * 1024
FV_DOCS_MAX    :: 8
FV_POLL_S      :: 0.75
FV_MATCHES_MAX :: 400
FV_INDEX_MAX   :: 200000
FV_WALK_MAX    :: 20000
FV_TOKENIZE_MAX :: 4000 // longer lines draw without syntax colours

Fv_Focus :: enum u8 {
	Tree,
	Editor,
	Filter,
	Find,
	Quote,
}

// Every file under the Files root, as a tree with git status. Built on the background queue.
Files_Index :: struct {
	root:      string, // heap; repository top (or the folder when it is not a repository)
	cwd:       string, // heap; the folder it was asked for
	git:       bool,
	text:      string, // heap; the paths slice into it
	paths:     [dynamic]string,
	status:    []u8,   // per path: 0, 'A', 'M', 'D', 'R'
	changed:   []bool, // per tree node: a folder holding a changed file
	tree:      Ftree,
	truncated: bool,
	allocator: runtime.Allocator,
}

files_index_free :: proc(x: ^Files_Index) {
	if x == nil do return
	a := x.allocator
	delete(x.root, a)
	delete(x.cwd, a)
	delete(x.text, a)
	delete(x.paths)
	delete(x.status, a)
	delete(x.changed, a)
	ftree_destroy(&x.tree)
	free(x, a)
}

Files_View :: struct {
	idx:          ^Files_Index,
	idx_cwd:      [1024]u8, // the folder the index was asked for
	idx_cwd_len:  int,
	rows:         [dynamic]Ftree_Row,
	rows_dirty:   bool,
	expanded:     map[Path_Key]bool, // open folders (path_keys.odin)
	matches:      [dynamic]i32, // filter results: path indices
	match_q:      [256]u8,
	match_q_len:  int,
	match_idx:    ^Files_Index,
	filter:       Text_Field,
	tree_scroll:  Scroll_Area,
	tree_cur:     int, // keyboard row
	docs:         [dynamic]^File_Doc,
	doc:          ^File_Doc,
	index_long, wanted_long, quote_long: string,
	want_rel:     [1024]u8, // file asked for while it loads in the background
	want_rel_len: int,
	scroll:       Scroll_Area,
	hscroll:      f32,
	focus:        Fv_Focus,
	find:         Text_Field,
	find_open:    bool,
	find_hits:    [dynamic]Fd_Pos,
	find_q:       [256]u8,
	find_q_len:   int,
	find_ver:     u64,
	find_doc:     ^File_Doc,
	find_cur:     int,
	goto_line:    i32, // 1-based, applied once the doc is showing
	goto_col:     i32,
	poll_t:       f64,
	disk_changed: bool,
	tree_only:    bool, // narrow pane: the tree replaces the file
	dragging:     bool,
	drag_mode:    u8,     // 0 = char, 1 = word (double-click), 2 = line (triple-click)
	drag_anc_lo:  Fd_Pos, // initial word/line anchor start
	drag_anc_hi:  Fd_Pos, // initial word/line anchor end
	marked:       [64]u8,
	marked_len:   int,
	// Gutter marks from the Uncommitted diff of the open file.
	marks_key:    u64,
	marks:        map[i32]u8, // new line -> 'A' added / 'M' modified
	counts_key:   u64,
	counts:       map[string][2]i32,
	// Geometry of the last frame
	side_r:       Rect,
	tabs_r:       [2]Rect,
	filter_r:     Rect,
	tree_r:       Rect,
	body_r:       Rect,
	text_r:       Rect,
	path_r:       Rect,
	save_r:       Rect,
	open_r:       Rect,
	reload_r:     Rect,
	notice_x_r:   Rect,
	find_r:       Rect,
	find_field_r: Rect,
	find_prev_r:  Rect,
	find_next_r:  Rect,
	find_close_r: Rect,
	tb_find_r:    Rect,
	tb_quote_r:   Rect,
	gutter_q_r:   Rect,
	gutter_q_ln:  i32,
	// Quote lines into active session's composer
	quote_open:     bool,
	quote_field:    Text_Field,
	quote_store:    [512]u8,
	quote_lo:       i32, // 1-based inclusive
	quote_hi:       i32,
	quote_code:     [dynamic]u8,
	quote_r:        Rect,
	quote_field_r:  Rect,
	quote_ok_r:     Rect,
	quote_cancel_r: Rect,
	ime_quote:      [4]f32,
	pic:          Pic_View,
	pic_out_r:    Rect,
	pic_in_r:     Rect,
	pic_pct_r:    Rect,
	hires_asked:  bool, // this frame drew from the full-size copy (fv_hires_settle)
	hires_held:   bool,
	tb_read_r:    Rect,
	code_x:       f32,
	mw:           f32,
	ime_filter:   [4]f32,
	ime_find:     [4]f32,
}

g_fv: Files_View

// ── Background jobs: the index, and large files ─────────────────────────────

@(private = "file") g_fx_busy:     bool
g_fx_again: bool // asked for again while a load runs
@(private = "file") g_fx_cwd:      string // heap, the job's input
@(private = "file") g_fx_out:      ^Files_Index
@(private = "file") g_fd_busy:     bool
@(private = "file") g_fd_path:     string
@(private = "file") g_fd_rel:      string
@(private = "file") g_fd_out:      ^File_Doc

// Do not display another project's index or quote while the new one loads.
// Dirty documents stay in the document cache under their absolute paths.
fv_parent_target :: proc(cwd: string) {
	if fv_index_cwd() != cwd {
		fv_clear_wanted()
		fv_quote_cancel()
	}
	if x := g_fv.idx; x != nil && x.cwd != cwd {
		clear(&g_fv.rows)
		g_fv.idx, g_fv.match_idx, g_fv.rows_dirty = nil, nil, true
		g_fv.tree_scroll, g_fv.tree_cur = {}, 0
		files_index_free(x)
	}
	if d := g_fv.doc; d != nil && !strings.has_prefix(d.path,fmt.tprintf("%s/",cwd)) {
		g_fv.doc, g_fv.find_open = nil,false
	}
}

// One cached document may be opened from both a parent and a checkout.
fv_rel :: proc(d: ^File_Doc) -> string {
	root := fv_root()
	if root != "" && len(d.path)>len(root) && d.path[len(root)]=='/' && path_same(d.path[:len(root)],root) do return d.path[len(root)+1:]
	return d.rel
}

fv_root :: proc() -> string {
	if g_dv.multi != nil do return g_dv.multi.cwd
	return g_fv.idx != nil ? g_fv.idx.root : ""
}

fv_index_loading :: proc() -> bool {
	return g_fx_busy
}

// Whether the loaded index has `rel`.
fv_index_lists :: proc(rel: string) -> bool {
	if g_fv.idx == nil do return false
	for p in g_fv.idx.paths do if p == rel do return true
	return false
}

// Asks for the index of `cwd` (refreshes it when it is already showing).
fv_index_request :: proc(cwd: string) {
	if len(cwd) == 0 do return
	changes_own(&g_fv.index_long,len(cwd)>len(g_fv.idx_cwd) ? cwd : "")
	ws_set(g_fv.idx_cwd[:], &g_fv.idx_cwd_len, cwd)
	if g_fx_busy {
		g_fx_again = true
		return
	}
	h := runtime.heap_allocator()
	delete(g_fx_cwd, h)
	g_fx_cwd = strings.clone(cwd, h)
	g_fx_busy = true
	g_fx_again = false
	diri_os_dispatch_async_bg(fx_job_work, fx_job_done, nil)
}

@(private = "file")
fx_job_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_fx_out = files_index_load(g_fx_cwd, runtime.heap_allocator())
}

@(private = "file")
fx_job_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_fx_busy = false
	x := g_fx_out
	g_fx_out = nil
	want := fv_index_cwd()
	if x != nil && g_fx_cwd == want {
		fv_index_install(x)
	} else {
		files_index_free(x)
	}
	if g_fx_again || g_fx_cwd != want do fv_index_request(want)
	diri_os_request_render()
}

// Loads the index of `cwd` on this thread and shows it (tests; the app uses fv_index_request).
fv_index_load_now :: proc(cwd: string) {
	changes_own(&g_fv.index_long,len(cwd)>len(g_fv.idx_cwd) ? cwd : "")
	ws_set(g_fv.idx_cwd[:], &g_fv.idx_cwd_len, cwd)
	fv_index_install(files_index_load(cwd, runtime.heap_allocator()))
}

fv_index_install :: proc(x: ^Files_Index) {
	{
		old := g_fv.idx
		g_fv.idx = x
		g_fv.rows_dirty = true
		g_fv.match_idx = nil
		if old != nil && old.root != x.root {
			g_fv.tree_scroll.offset = 0
			g_fv.tree_cur = 0
			if d := g_fv.doc; d != nil && !strings.has_prefix(d.path, strings.concatenate({x.root, "/"}, context.temp_allocator)) {
				g_fv.doc = nil
				g_fv.find_open = false
				diff_title_sync(&g_app)
			}
		}
		files_index_free(old)
		// A file opened before the index landed (a link click): show where it is.
		if d := g_fv.doc; d != nil && strings.has_prefix(d.path, strings.concatenate({x.root, "/"}, context.temp_allocator)) do fv_reveal(fv_rel(d))
	}
}

// Reads the file list (git: tracked + untracked, not ignored; else a bounded folder walk) and
// git status. Background only.
files_index_load :: proc(cwd: string, h: runtime.Allocator) -> ^Files_Index {
	x := new(Files_Index, h)
	x.allocator = h
	top, ok := cp_git(cwd, {"rev-parse", "--show-toplevel"})
	x.git = ok && len(top) > 0
	root := x.git ? top : strings.trim_right(cwd, "/")
	x.root = strings.clone(root, h)
	x.cwd = strings.clone(cwd, h)
	text := ""
	if x.git {
		if out, lok := cp_git(root, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"}); lok do text = out
	} else {
		text = fx_walk(root)
	}
	x.text = strings.clone(text, h)
	x.paths = make([dynamic]string, 0, strings.count(x.text, "\x00") + 1, h)
	rest := x.text
	for p in strings.split_iterator(&rest, "\x00") {
		if len(p) == 0 do continue
		if len(x.paths) >= FV_INDEX_MAX {
			x.truncated = true
			break
		}
		append(&x.paths, p)
	}
	ftree_build(&x.tree, x.paths[:], h)
	x.status = make([]u8, len(x.paths), h)
	x.changed = make([]bool, len(x.tree.nodes), h)
	if x.git {
		st, sok := cp_git(root, {"status", "--porcelain=v1", "-z", "--untracked-files=all"})
		if sok && len(st) > 0 {
			m := make(map[string]u8, 64, context.temp_allocator)
			srest := st
			for len(srest) > 3 {
				nul := strings.index_byte(srest, 0)
				rec := nul >= 0 ? srest[:nul] : srest
				srest = nul >= 0 ? srest[nul + 1:] : ""
				if len(rec) < 4 do continue
				xy := rec[:2]
				path := rec[3:]
				letter := u8('M')
				switch {
				case xy == "??":
					letter = 'A'
				case xy[0] == 'D' || xy[1] == 'D':
					letter = 'D'
				case xy[0] == 'A':
					letter = 'A'
				case xy[0] == 'R' || xy[0] == 'C':
					letter = 'R'
					// The old name follows.
					if n2 := strings.index_byte(srest, 0); n2 >= 0 do srest = srest[n2 + 1:]
				}
				m[path] = letter
			}
			for p, i in x.paths do x.status[i] = m[p]
		}
		for n, ni in x.tree.nodes {
			if n.entry < 0 || x.status[n.entry] == 0 do continue
			for pa := x.tree.nodes[ni].parent; pa > 0; pa = x.tree.nodes[pa].parent {
				if x.changed[pa] do break
				x.changed[pa] = true
			}
		}
	}
	return x
}

FV_WALK_SKIP :: [?]string{".git", "node_modules", ".DS_Store", ".build", "DerivedData", "__pycache__"}

// NUL-separated relative paths of the files under `root` (bounded).
@(private = "file")
fx_walk :: proc(root: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	n := 0
	walk :: proc(b: ^strings.Builder, root, rel: string, depth: int, n: ^int) {
		if depth > 14 || n^ >= FV_WALK_MAX do return
		dir := len(rel) > 0 ? fmt.tprintf("%s/%s", root, rel) : root
		fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do return
		for fi in fis {
			skip := false
			for s in FV_WALK_SKIP do if fi.name == s do skip = true
			if skip do continue
			child := len(rel) > 0 ? fmt.tprintf("%s/%s", rel, fi.name) : fi.name
			if fi.type == .Directory {
				walk(b, root, child, depth + 1, n)
			} else if fi.type == .Regular || fi.type == .Symlink {
				strings.write_string(b, child)
				strings.write_byte(b, 0)
				n^ += 1
				if n^ >= FV_WALK_MAX do return
			}
		}
	}
	walk(&b, root, "", 0, &n)
	return strings.to_string(b)
}

@(private = "file")
fd_job_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_fd_out = fd_load(g_fd_path, g_fd_rel, runtime.heap_allocator())
}

@(private = "file")
fd_job_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_fd_busy = false
	d := g_fd_out
	g_fd_out = nil
	h := runtime.heap_allocator()
	if d != nil && fv_wanted() == d.rel && d.path == fv_abs_path(d.rel) {
		d.reading = g_fv.goto_line <= 0 && d.kind == .Text && file_is_markdown_path(d.rel)
		fv_adopt_doc(d)
		fv_clear_wanted()
	} else if d != nil {
		fd_destroy(d)
	}
	delete(g_fd_path, h)
	delete(g_fd_rel, h)
	g_fd_path, g_fd_rel = "", ""
	// Another file was asked for meanwhile.
	if g_fv.want_rel_len > 0 do fv_open(strings.clone(fv_wanted(),context.temp_allocator), g_fv.goto_line, g_fv.goto_col)
	diri_os_request_render()
}

// ── Opening files ────────────────────────────────────────────────────────────

fv_abs_path :: proc(rel: string) -> string {
	if path_abs(rel) do return rel
	// A space's settings belong to its own folder, even inside a checkout.
	if root := diff_view_cwd(); space_folder_index(root) >= 0 do return fmt.tprintf("%s/%s", root, rel)
	root := fv_root()
	if g_dv.multi == nil && diff_view_cwd() != "" && (g_fv.idx == nil || g_fv.idx.cwd != diff_view_cwd()) {
		// The index has not landed yet, or is still the last project's: paths are relative to the repository top.
		root = diff_view_cwd()
		if t, ok := cp_git(root, {"rev-parse", "--show-toplevel"}); ok && len(t) > 0 do root = t
	}
	if len(root) == 0 do return rel
	return fmt.tprintf("%s/%s", root, rel)
}

@(private = "file")
fv_adopt_doc :: proc(d: ^File_Doc) {
	append(&g_fv.docs, d)
	fv_show_doc(d)
	// Keep at most FV_DOCS_MAX docs: drop the oldest clean one that is not showing.
	if len(g_fv.docs) > FV_DOCS_MAX {
		for od, i in g_fv.docs {
			if od != g_fv.doc && !fd_dirty(od) {
				ordered_remove(&g_fv.docs, i)
				if g_fv.find_doc == od do g_fv.find_doc = nil
				fr_forget(od)
				fd_destroy(od)
				break
			}
		}
	}
}

@(private = "file")
fv_show_doc :: proc(d: ^File_Doc) {
	if g_fv.doc != d {
		g_fv.doc = d
		diff_title_sync(&g_app)
		g_fv.scroll.offset = 0
		g_fv.hscroll = 0
		g_fv.disk_changed = false
		g_fv.marks_key = 0
		g_fv.marked_len = 0
		g_fv.dragging = false
		g_fv.quote_open = false
		changes_own(&g_fv.quote_long,"")
		if g_fv.focus == .Quote do g_fv.focus = .Editor
		pic_reset(&g_fv.pic)
	}
	g_fv.tree_only = false
	if g_fv.goto_line > 0 do d.reading = false // the line is in the source
	if d.kind == .Text do g_fv.focus = .Editor
	if g_fv.goto_line > 0 && d.kind == .Text {
		p := fd_clamp(d, Fd_Pos{g_fv.goto_line - 1, 0})
		s := fd_line(d, p.line)
		col := g_fv.goto_col > 0 ? fd_col_to_byte(s, f32(g_fv.goto_col - 1)) : i32(len(fd_leading_ws(s)))
		d.cur = fd_clamp(d, Fd_Pos{p.line, col})
		d.anc = d.cur
		d.want_col = -1
		// Centre the line.
		g_fv.scroll.offset = max(0, f32(p.line) * FV_LINE_H - max(0, g_fv.text_r.h * 0.4))
	}
	g_fv.goto_line, g_fv.goto_col = 0, 0
	fv_reveal(fv_rel(d))
}

// Opens `rel` (relative to the Files root, or absolute) at `line`/`col` (1-based, 0 = keep).
fv_open :: proc(rel: string, line: i32 = 0, col: i32 = 0, sync := false) {
	if len(rel) == 0 do return
	if m := g_dv.multi; m != nil {
		if !changes_relative(rel) do return
		if version, ok := changes_file_version(m.cwd,rel); !ok || version.id == {} do return
		m.layout_rev += 1
	}
	g_fv.goto_line, g_fv.goto_col = line, col
	path := fv_abs_path(rel)
	for d in g_fv.docs {
		if d.path == path {
			fv_clear_wanted()
			fv_show_doc(d)
			return
		}
	}
	size: i64 = 0
	if info, err := os.stat(path, context.temp_allocator); err == nil do size = info.size
	if sync || size <= FV_SYNC_BYTES || file_is_image_path(rel) {
		fv_clear_wanted()
		d := fd_load(path, rel, runtime.heap_allocator())
		d.reading = line <= 0 && d.kind == .Text && file_is_markdown_path(rel)
		fv_adopt_doc(d)
		return
	}
	changes_own(&g_fv.wanted_long,len(rel)>len(g_fv.want_rel) ? rel : "")
	ws_set(g_fv.want_rel[:], &g_fv.want_rel_len, rel)
	g_fv.tree_only = false
	fv_reveal(rel)
	if g_fd_busy do return // fd_job_done opens it next
	h := runtime.heap_allocator()
	g_fd_path = strings.clone(path, h)
	g_fd_rel = strings.clone(rel, h)
	g_fd_busy = true
	diri_os_dispatch_async_bg(fd_job_work, fd_job_done, nil)
}

// Expands the folders above `rel` and scrolls the tree to it.
fv_reveal :: proc(rel: string) {
	x := g_fv.idx
	if x == nil do return
	for i in 0 ..< len(rel) {
		if rel[i] != '/' do continue
		if key := path_key(path_root(x.root), rel[:i]); !g_fv.expanded[key] {
			path_keys_set(&g_fv.expanded, key, true)
			g_fv.rows_dirty = true
		}
	}
	fv_rows_refresh()
	for r, i in g_fv.rows {
		if x.tree.nodes[r.node].path == rel {
			g_fv.tree_cur = i
			y := f32(i) * FV_ROW_H
			h := g_fv.tree_r.h
			if h > 0 && (y < g_fv.tree_scroll.offset || y + FV_ROW_H > g_fv.tree_scroll.offset + h) {
				g_fv.tree_scroll.offset = max(0, y - h * 0.4)
			}
			break
		}
	}
}

@(private = "file")
fv_is_open :: proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {
	return fv_dir_is_open(t.nodes[node].path)
}

fv_rows_refresh :: proc() {
	if !g_fv.rows_dirty || g_fv.idx == nil do return
	g_fv.rows_dirty = false
	if g_fv.rows == nil do g_fv.rows = make([dynamic]Ftree_Row, 0, 256, runtime.heap_allocator())
	ftree_rows(&g_fv.idx.tree, &g_fv.rows, fv_is_open, nil)
	g_fv.tree_scroll.content_h = f32(len(g_fv.rows)) * FV_ROW_H + 8
	g_fv.tree_cur = clamp(g_fv.tree_cur, 0, max(0, len(g_fv.rows) - 1))
}

fv_dir_is_open :: proc(path: string) -> bool {
	return g_fv.expanded[path_key(path_root(fv_root()), path)]
}

fv_toggle_dir :: proc(path: string) {
	path_keys_toggle(&g_fv.expanded, path_key(path_root(fv_root()), path))
	g_fv.rows_dirty = true
}

// Filter results for the current query (best first). Rebuilt only when the query or index changes.
@(private = "file")
fv_matches_refresh :: proc() {
	q := strings.trim_space(field_str(&g_fv.filter))
	x := g_fv.idx
	if x == nil do return
	if g_fv.match_idx == x && string(g_fv.match_q[:g_fv.match_q_len]) == q do return
	g_fv.match_idx = x
	g_fv.match_q_len = copy(g_fv.match_q[:], q)
	if g_fv.matches == nil do g_fv.matches = make([dynamic]i32, 0, FV_MATCHES_MAX, runtime.heap_allocator())
	clear(&g_fv.matches)
	g_fv.tree_cur = 0
	g_fv.tree_scroll.offset = 0
	if len(q) == 0 do return
	lq := strings.to_lower(q, context.temp_allocator)
	Scored :: struct {
		i: i32,
		s: int,
	}
	best := make([dynamic]Scored, 0, FV_MATCHES_MAX + 1, context.temp_allocator)
	for p, i in x.paths {
		s := ftree_fuzzy_score(lq, p)
		if s < 0 do continue
		if len(best) == FV_MATCHES_MAX && s <= best[len(best) - 1].s do continue
		// Insert in order (small list).
		k := len(best)
		for k > 0 && best[k - 1].s < s do k -= 1
		inject_at(&best, k, Scored{i32(i), s})
		if len(best) > FV_MATCHES_MAX do pop(&best)
	}
	for b in best do append(&g_fv.matches, b.i)
}

@(private = "file")
fv_filtering :: proc() -> bool {
	return len(strings.trim_space(field_str(&g_fv.filter))) > 0
}

// ── Disk changes ─────────────────────────────────────────────────────────────

// Called every frame while the Files view shows: re-reads the open file when it changed on disk
// (an agent edited it) and has no unsaved edits.
@(private = "file")
fv_poll_disk :: proc(now: f64) {
	d := g_fv.doc
	if d == nil || d.kind == .Missing || now - g_fv.poll_t < FV_POLL_S do return
	g_fv.poll_t = now
	info, err := os.stat(d.path, context.temp_allocator)
	if err != nil do return
	mt := time.to_unix_nanoseconds(info.modification_time)
	if mt == d.mtime && info.size == d.size do return
	if fd_dirty(d) {
		g_fv.disk_changed = true
		return
	}
	fv_reload(d)
}

@(private = "file")
fv_reload :: proc(d: ^File_Doc) {
	nd := fd_load(d.path, d.rel, runtime.heap_allocator())
	if nd.kind == .Text do nd.cur = fd_clamp(nd, d.cur)
	nd.anc = nd.cur
	nd.reading = d.reading && nd.kind == .Text
	if nd.kind == .Image {
		nd.repainted = true
		if !g_zoom.active do _ = diri_os_zoom_image(nil, nil, nil) // read it again
	}
	for od, i in g_fv.docs {
		if od == d {
			g_fv.docs[i] = nd
			break
		}
	}
	if g_fv.find_doc == d do g_fv.find_doc = nil
	if g_fv.doc == d do g_fv.doc = nd
	fr_forget(d)
	fd_destroy(d)
	g_fv.disk_changed = false
	g_fv.marks_key = 0
}

fv_save :: proc() -> bool {
	d := g_fv.doc
	if d == nil || !fd_save(d) do return false
	g_fv.disk_changed = false
	g_fv.marks_key = 0
	fv_after_files_changed()
	return true
}

// The work tree changed under the view (a save, a run ended): refresh status and the diff.
fv_after_files_changed :: proc() {
	if g_dv.multi != nil { fv_index_request(diff_view_cwd()); changes_refresh(&g_dv); return }
	if g_fv.idx_cwd_len > 0 do fv_index_request(fv_index_cwd())
	if g_dv.cwd_len == 0 do return
	diff_request(diff_view_cwd(), diff_view_tid(), .Uncommitted, urgent = true)
	if g_dv.filter != .All do diff_view_refresh()
}

// ── Decorations from the Uncommitted diff ───────────────────────────────────

@(private = "file")
fv_uncommitted :: proc() -> ^Diff_Result {
	if g_dv.multi != nil || g_dv.cwd_len == 0 do return nil
	return diff_cache_get(diff_view_cwd(), diff_view_tid(), .Uncommitted)
}

@(private = "file")
fv_counts_refresh :: proc() {
	r := fv_uncommitted()
	key: u64 = r != nil ? r.serial : 0
	if key == g_fv.counts_key do return
	g_fv.counts_key = key
	for k in g_fv.counts do delete(k)
	clear(&g_fv.counts)
	if r == nil do return
	for &f in r.patch.files {
		g_fv.counts[strings.clone(diff_file_display_path(&f))] = {i32(f.additions), i32(f.deletions)}
	}
}

// Added / modified lines of the open file (only while it has no unsaved edits: lines move).
@(private = "file")
fv_marks_refresh :: proc() {
	d := g_fv.doc
	r := fv_uncommitted()
	if d == nil || r == nil || fd_dirty(d) {
		if g_fv.marks_key != 0 {
			clear(&g_fv.marks)
			g_fv.marks_key = 0
		}
		return
	}
	key := r.serial ~ (u64(uintptr(d)) << 20)
	if key == g_fv.marks_key do return
	g_fv.marks_key = key
	clear(&g_fv.marks)
	p := &r.patch
	for &f in p.files {
		if diff_file_display_path(&f) != fv_rel(d) do continue
		for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
			h := &p.hunks[hi]
			for li in h.first_line ..< h.first_line + h.line_count {
				ln := &p.lines[li]
				if ln.kind != .Add do continue
				g_fv.marks[ln.new_no] = ln.pair >= 0 ? 'M' : 'A'
			}
		}
		break
	}
}

// ── Drawing ──────────────────────────────────────────────────────────────────

fv_status_color :: proc(th: ^Theme, s: u8) -> Color {
	// @pierre/trees git status colours.
	switch s {
	case 'A': return rgba_hex(th.dark ? 0x00CAB1 : 0x16A994)
	case 'M': return rgba_hex(th.dark ? 0x08C0EF : 0x1CA1C7)
	case 'R': return rgba_hex(th.dark ? 0xFFD452 : 0xD5A910)
	case 'D': return rgba_hex(th.dark ? 0xFF6762 : 0xFF2E3F)
	}
	return th.text
}

// One tree row: guides, chevron or file glyph, name, and the right lane (counts, status letter or
// a folder's change dot).
fv_draw_tree_row :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, depth: i32, name, hint: string, is_dir, open: bool, status: u8, add, del: i32, dot, selected, hovered, guides: bool, external := false) {
	rr := Rect{r.x + 6, r.y + 1, r.w - 12, r.h - 2}
	if selected {
		if !skin_draw_selection_row(dl, rr, 6, th) do draw_rect(dl, rr, th.active_fill, 6)
	} else if hovered {
		if !skin_draw_hover_row(dl, rr, 6, th) do draw_rect(dl, rr, th.hover_fill, 6)
	}
	sel_gloss := selected && skin_has_classic_selection(th)
	sel_invert := sel_gloss && skin_selection_is_dark_bg(th)
	base_x := rr.x + 8
	if guides {
		gc := sel_invert ? Color{1, 1, 1, 0.35} : Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], th.text_muted[3] * 0.25}
		for d in 0 ..< depth do draw_rect(dl, Rect{base_x + f32(d) * FV_INDENT + 6, r.y, 1, r.h}, gc)
	}
	ix := base_x + f32(depth) * FV_INDENT
	cy := r.y + r.h * 0.5
	col := sel_gloss ? skin_selection_fg(th, true, th.text) : (status != 0 ? fv_status_color(th, status) : (is_dir ? th.text_secondary : th.text))
	if is_dir {
		draw_ui_icon(dl, open ? .Chevron_Down : .Chevron_Right, ix + 6, cy, 11, sel_gloss ? skin_selection_fg(th, true, th.text) : (hovered ? th.text : th.text_muted))
	} else {
		icon := external && hovered ? UI_Icon.Link_External_01 : UI_Icon.File_06
		icol := sel_gloss ? skin_selection_fg(th, true, th.text) : (status != 0 ? col : (external && hovered ? th.text_secondary : th.text_muted))
		draw_ui_icon(dl, icon, ix + 6, cy, 11.5, icol)
	}
	// Right lane.
	right := rr.x + rr.w - 8
	if is_dir {
		if dot {
			dc := sel_invert ? Color{1, 1, 1, 0.85} : fv_status_color(th, 'M')
			if !sel_invert do dc[3] *= 0.5
			draw_rect(dl, Rect{right - 6, cy - 3, 6, 6}, dc, 3)
			right -= 14
		}
	} else {
		if status != 0 {
			lb := [1]u8{status}
			draw_text_right(dl, string(lb[:]), Rect{rr.x, r.y, right - rr.x + 1, r.h}, 0, 11.5, col, .Semibold)
			right -= 16
		}
		if add > 0 || del > 0 {
			ab, db: [16]u8
			if del > 0 {
				ds := fmt.bprintf(db[:], "-%d", del)
				draw_text_right(dl, ds, Rect{rr.x, r.y, right - rr.x, r.h}, 0, 11, sel_gloss ? Color{1, 0.82, 0.82, 1} : skin_danger(), .Mono)
				right -= measure_text(ds, 11, .Mono) + 5
			}
			if add > 0 {
				as := fmt.bprintf(ab[:], "+%d", add)
				draw_text_right(dl, as, Rect{rr.x, r.y, right - rr.x, r.h}, 0, 11, sel_gloss ? Color{0.82, 1, 0.86, 1} : th.status_active, .Mono)
				right -= measure_text(as, 11, .Mono) + 5
			}
		}
	}
	tx := ix + 16
	avail := max(0, right - 6 - tx)
	nw := draw_text_ellipsized(dl, name, tx, r, avail, 12.5, col, .Regular)
	if len(hint) > 0 && avail - nw > 30 {
		hcol := sel_gloss ? Color{1, 1, 1, 0.82} : th.text_muted
		draw_text_ellipsized(dl, hint, tx + nw + 6, r, avail - nw - 6, 11.5, hcol, .Regular)
	}
}

// The All files list: filter field, then the tree (or filter results).
fv_draw_side :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, r: Rect, mx, my: f32, focused, blocked: bool, dt: f32) -> (anim: bool) {
	v := &g_fv
	x := v.idx
	fv_counts_refresh()
	fr := Rect{r.x + 8, r.y + 4, r.w - 16, FV_FILTER_H - 8}
	v.filter_r = fr
	f_on := focused && v.focus == .Filter
	if !skin_draw_input_well(dl, fr, 2.0, th, f_on) {
		draw_rect(dl, fr, th.hover_fill, 6, f_on ? th.border_strong : th.border, 1)
	}
	draw_search_icon(dl, fr.x + 13, fr.y + fr.h * 0.5, th.text_muted)
	_ = ff_line_draw(dl, Rect{fr.x + 26, fr.y, fr.w - 32, fr.h}, &v.filter, "Find a file", f_on && !blocked, th, &v.ime_filter, 12.5)
	tr := Rect{r.x, r.y + FV_FILTER_H, r.w, max(0, r.h - FV_FILTER_H)}
	v.tree_r = tr
	if x == nil {
		draw_text_center(dl, fv_index_loading() ? "Loading…" : "", tr, 12, th.text_muted)
		return fv_index_loading()
	}
	hov_tree := !blocked && rect_contains(tr, mx, my)
	open_rel := v.doc != nil ? fv_rel(v.doc) : fv_wanted()
	old := clip_push(dl, tr)
	if fv_filtering() {
		fv_matches_refresh()
		v.tree_scroll.content_h = f32(len(v.matches)) * FV_ROW_H + 8
		scroll_area_clamp(&v.tree_scroll, tr.h)
		anim |= scroll_area_step(&v.tree_scroll, tr.h, dt)
		if len(v.matches) == 0 do draw_text_center(dl, "No matching files", Rect{tr.x, tr.y, tr.w, 60}, 12, th.text_muted)
		first := max(0, int(scroll_shown(&v.tree_scroll) / FV_ROW_H))
		last := min(len(v.matches), first + int(tr.h / FV_ROW_H) + 2)
		for i in first ..< last {
			pi := v.matches[i]
			p := x.paths[pi]
			rr := Rect{tr.x, tr.y + 4 + f32(i) * FV_ROW_H - scroll_shown(&v.tree_scroll), tr.w, FV_ROW_H}
			name, dir := p, ""
			if sl := strings.last_index_byte(p, '/'); sl >= 0 do name, dir = p[sl + 1:], p[:sl]
			c := v.counts[p]
			fv_draw_tree_row(dl, th, rr, 0, name, dir, false, false, x.status[pi], c[0], c[1], false,
				i == v.tree_cur || p == open_rel, hov_tree && rect_contains(rr, mx, my), false, file_open_as(p, listed = true) == .Default_App)
		}
	} else {
		fv_rows_refresh()
		scroll_area_clamp(&v.tree_scroll, tr.h)
		anim |= scroll_area_step(&v.tree_scroll, tr.h, dt)
		first := max(0, int(scroll_shown(&v.tree_scroll) / FV_ROW_H) - 1)
		last := min(len(v.rows), first + int(tr.h / FV_ROW_H) + 3)
		for i in first ..< last {
			row := v.rows[i]
			n := &x.tree.nodes[row.node]
			rr := Rect{tr.x, tr.y + 4 + f32(i) * FV_ROW_H - scroll_shown(&v.tree_scroll), tr.w, FV_ROW_H}
			is_dir := n.entry < 0
			st: u8 = 0
			c: [2]i32
			if !is_dir {
				st = x.status[n.entry]
				c = v.counts[n.path]
			}
			sel := (focused && v.focus == .Tree && i == v.tree_cur) || (!is_dir && n.path == open_rel)
			fv_draw_tree_row(dl, th, rr, row.depth, row.name, "", is_dir, is_dir && fv_dir_is_open(n.path), st, c[0], c[1],
				is_dir && x.changed[row.node], sel, hov_tree && rect_contains(rr, mx, my), hov_tree, !is_dir && file_open_as(n.path, listed = true) == .Default_App)
		}
		if len(v.rows) == 0 do draw_text_center(dl, "No files", Rect{tr.x, tr.y, tr.w, 60}, 12, th.text_muted)
	}
	dl.clip = old
	anim |= draw_overlay_scrollbar(dl, tr, &v.tree_scroll, mx, my, th, dt)
	return
}

// The file toolbar: path, unsaved dot; on the right Quote (when selected), Save (while edited),
// Find and Open in default app.
fv_draw_toolbar :: proc(dl: ^Draw_List, th: ^Theme, tb: Rect, mx, my: f32, blocked, narrow: bool) {
	v := &g_fv
	d := v.doc
	v.save_r, v.open_r, v.path_r, v.tb_find_r, v.tb_quote_r, v.tb_read_r = {}, {}, {}, {}, {}, {}
	rel := d != nil ? fv_rel(d) : fv_wanted()
	if len(rel) == 0 && !narrow do return
	rx := tb.x + tb.w - 10
	if d != nil {
		v.open_r = Rect{rx - 26, tb.y + (tb.h - 26) * 0.5, 26, 26}
		hov := !blocked && rect_contains(v.open_r, mx, my)
		osk := skin_draw_button(dl, v.open_r, 5.0, th, .Toolbar_Icon, hov, false, -1.0)
		if !osk && hov do draw_rect(dl, v.open_r, th.hover_fill, 7)
		draw_ui_icon(dl, .Link_External_01, v.open_r.x + 13, v.open_r.y + 13, 13, (hov || osk) ? th.text : th.text_muted)
		tip_hov(hov, v.open_r, tip_tr(.Tip_Open_Default_App))
		rx = v.open_r.x - 4
		if d.kind == .Text {
			v.tb_find_r = Rect{rx - 26, tb.y + (tb.h - 26) * 0.5, 26, 26}
			fh := !blocked && rect_contains(v.tb_find_r, mx, my)
			fsk := skin_draw_button(dl, v.tb_find_r, 5.0, th, v.find_open ? .Primary : .Toolbar_Icon, fh, false, -1.0)
			if !fsk && (v.find_open || fh) do draw_rect(dl, v.tb_find_r, v.find_open ? th.active_fill : th.hover_fill, 7)
			draw_ui_icon(dl, .Search_Md, v.tb_find_r.x + 13, v.tb_find_r.y + 13, 13, (fsk && v.find_open) ? skin_primary_btn_fg(th) : ((v.find_open || fh || fsk) ? th.text : th.text_muted))
			tip_hov(fh, v.tb_find_r, tip_tr(.Tip_Diff_Find), "⌘F")
			rx = v.tb_find_r.x - 4
			if file_is_markdown_path(d.rel) {
				v.tb_read_r = Rect{rx - 26, tb.y + (tb.h - 26) * 0.5, 26, 26}
				rh := !blocked && rect_contains(v.tb_read_r, mx, my)
				rsk := skin_draw_button(dl, v.tb_read_r, 5.0, th, .Toolbar_Icon, rh, false, -1.0)
				if !rsk && rh do draw_rect(dl, v.tb_read_r, th.hover_fill, 7)
				draw_ui_icon(dl, d.reading ? .Code_Brackets : .Book_Open, v.tb_read_r.x + 13, v.tb_read_r.y + 13, 13, (rh || rsk) ? th.text : th.text_muted)
				tip_hov(rh, v.tb_read_r, tip_tr(d.reading ? .Tip_Md_Source : .Tip_Md_Reading))
				rx = v.tb_read_r.x - 4
			}
			rx -= 2
		}
		if fd_dirty(d) {
			w := measure_text("Save", 12, .Regular) + 22
			v.save_r = Rect{rx - w, tb.y + (tb.h - 26) * 0.5, w, 26}
			sh := !blocked && rect_contains(v.save_r, mx, my)
			if skin_draw_button(dl, v.save_r, 13, th, .Primary, sh, false, -1.0) {
				draw_text_center(dl, "Save", v.save_r, 12, skin_primary_btn_fg(th), .Regular)
			} else {
				draw_rect(dl, v.save_r, sh ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
				draw_text_center(dl, "Save", v.save_r, 12, th.primary_fg, .Regular)
			}
			tip_hov(sh, v.save_r, "", key_label("⌘S"))
			rx = v.save_r.x - 8
		}
		if fv_editing(d) {
			if _, _, has_sel := fd_sel(d); has_sel {
				w := measure_text("Quote", 12, .Regular) + 34
				v.tb_quote_r = Rect{rx - w, tb.y + (tb.h - 26) * 0.5, w, 26}
				qh := !blocked && rect_contains(v.tb_quote_r, mx, my)
				qsk := skin_draw_button(dl, v.tb_quote_r, 13, th, .Secondary, qh, false, -1.0)
				if !qsk do draw_rect(dl, v.tb_quote_r, qh ? th.active_fill : th.hover_fill, 13, th.border, 1)
				draw_ui_icon(dl, .Text_Quote, v.tb_quote_r.x + 13, v.tb_quote_r.y + 13, 12, (qh || qsk) ? th.text : th.text_secondary)
				draw_text_centered_y(dl, "Quote", v.tb_quote_r.x + 24, v.tb_quote_r, 12, (qh || qsk) ? th.text : th.text_secondary, .Regular)
				tip_hov(qh, v.tb_quote_r, tip_tr(.Tip_Quote_Lines), "⇧⌘L")
				rx = v.tb_quote_r.x - 8
			}
		}
	}
	// Path: folders muted, the name bright; in a narrow pane it toggles the tree.
	x0 := tb.x + 14
	pr := Rect{x0, tb.y, max(0, rx - x0 - 8), tb.h}
	v.path_r = pr
	old := clip_push(dl, pr)
	defer dl.clip = old
	if narrow {
		draw_ui_icon(dl, v.tree_only ? .Chevron_Left : .Folder, x0 + 7, tb.y + tb.h * 0.5, 12.5, th.text_muted)
		x0 += 20
	}
	if len(rel) == 0 do return
	name, dir := rel, ""
	if sl := strings.last_index_byte(rel, '/'); sl >= 0 do name, dir = rel[sl + 1:], rel[:sl + 1]
	nw := measure_text(name, 12.5, .Regular)
	avail := pr.x + pr.w - x0
	dw := min(measure_text(dir, 12.5, .Regular), max(0, avail - nw - 14))
	if dw > 20 {
		// Keep the end of the folder path (nearest the file) when it does not fit.
		full := measure_text(dir, 12.5, .Regular)
		if full <= dw {
			draw_text_ellipsized(dl, dir, x0, tb, dw + 2, 12.5, th.text_muted, .Regular)
		} else {
			cut := 0
			for cut < len(dir) && measure_text(dir[cut:], 12.5, .Regular) + measure_text("…", 12.5, .Regular) > dw do cut += 1
			draw_text_ellipsized(dl, strings.concatenate({"…", dir[cut:]}, context.temp_allocator), x0, tb, dw + 2, 12.5, th.text_muted, .Regular)
		}
		x0 += dw
	}
	nw2 := draw_text_ellipsized(dl, name, x0, tb, max(0, pr.x + pr.w - x0 - 12), 12.5, th.text, .Regular)
	if d != nil && fd_dirty(d) do draw_rect(dl, Rect{x0 + nw2 + 7, tb.y + tb.h * 0.5 - 3, 6, 6}, th.text_secondary, 3)
}

fv_draw_body :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, r: Rect, mx, my: f32, focused, blocked: bool, dt: f32, out_ime_rect: ^[4]f32) -> (anim: bool) {
	v := &g_fv
	v.body_r = r
	v.text_r = {}
	fv_poll_disk(app.elapsed_sec)
	d := v.doc
	if d == nil {
		msg := v.want_rel_len > 0 ? "Loading…" : (v.idx == nil ? "" : "Choose a file")
		draw_text_center(dl, msg, r, 12.5, th.text_muted)
		return v.want_rel_len > 0
	}
	body := r
	v.notice_x_r, v.reload_r = {}, {}
	if v.disk_changed {
		nr := Rect{r.x, r.y, r.w, 32}
		draw_rect(dl, nr, th.hover_fill)
		draw_rect(dl, Rect{nr.x, nr.y + nr.h - 1, nr.w, 1}, th.border)
		draw_text_ellipsized(dl, "This file changed on disk.", nr.x + 14, nr, nr.w - 160, 12, th.text_secondary)
		w := measure_text("Reload", 12, .Regular) + 20
		v.reload_r = Rect{nr.x + nr.w - 40 - w, nr.y + 4, w, 24}
		rh := !blocked && rect_contains(v.reload_r, mx, my)
		draw_rect(dl, v.reload_r, rh ? th.active_fill : th.surfaces[th.dark ? 3 : 1], 12, th.border, 1)
		draw_text_center(dl, "Reload", v.reload_r, 12, th.text)
		v.notice_x_r = Rect{nr.x + nr.w - 32, nr.y + 6, 20, 20}
		xh := !blocked && rect_contains(v.notice_x_r, mx, my)
		if xh do draw_rect(dl, v.notice_x_r, th.hover_fill, 6)
		draw_close_icon(dl, v.notice_x_r.x + 10, v.notice_x_r.y + 10, xh ? th.text : th.text_muted)
		body = Rect{r.x, r.y + nr.h, r.w, max(0, r.h - nr.h)}
	}
	switch d.kind {
	case .Missing:
		draw_text_center(dl, "This file no longer exists", body, 12.5, th.text_muted)
	case .Image:
		anim |= fv_draw_image(dl, th, d, body, mx, my, blocked, dt)
	case .Bytes:
		anim |= fv_draw_hex(dl, th, d, body, mx, my, blocked, dt)
	case .Text:
		if d.reading do anim |= fr_draw(dl, th, app, d, body, mx, my, blocked, dt)
		else do anim |= fv_draw_editor(dl, th, app, d, body, mx, my, focused, blocked, dt, out_ime_rect)
	}
	return
}

@(private = "file")
fv_size_label :: proc(n: i64, buf: []u8) -> string {
	switch {
	case n >= 1024 * 1024: return fmt.bprintf(buf, "%.1f MB", f64(n) / (1024 * 1024))
	case n >= 1024:        return fmt.bprintf(buf, "%.0f KB", f64(n) / 1024)
	}
	return fmt.bprintf(buf, "%d bytes", n)
}

FV_PIC_FOOT :: f32(34)

@(private = "file")
fv_draw_image :: proc(dl: ^Draw_List, th: ^Theme, d: ^File_Doc, r: Rect, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	v := &g_fv
	v.pic_out_r, v.pic_in_r, v.pic_pct_r = {}, {}, {}
	iw, ih, u0, v0, u1, v1: f32
	cp := strings.clone_to_cstring(d.path, context.temp_allocator)
	st := diri_os_image_slot(cp, &iw, &ih, &u0, &v0, &u1, &v1)
	if st == 0 {
		draw_text_center(dl, "Loading…", r, 12.5, th.text_muted)
		return true
	}
	if st < 0 || iw <= 0 || ih <= 0 {
		draw_text_center(dl, "This image can't be shown", r, 12.5, th.text_muted)
		return false
	}
	vp := Rect{r.x, r.y, r.w, max(1, r.h - FV_PIC_FOOT)}
	pad: f32 = 24
	sc := min(1.0, min(max(1, vp.w - pad * 2) / iw, max(1, vp.h - pad * 2) / ih))
	w, h := math.round(iw * sc), math.round(ih * sc)
	ir: Rect
	ir, anim = pic_frame(&v.pic, vp, Rect{vp.x + (vp.w - w) * 0.5, vp.y + (vp.h - h) * 0.5, w, h}, iw, dt)

	// The atlas copy is at most 1280 × 960 pixels. Past that, or when the file changed since the atlas took
	// it, draw from the full-size one the big view uses (attachment_zoom.odin), while it isn't open.
	full := false
	if !g_zoom.active && (d.repainted || (max(iw, ih) > 960 && ir.w * diri_os_pixel_scale() > iw * min(1, min(1280 / iw, 960 / ih)) * 1.05)) {
		hw, hh: f32
		got := diri_os_zoom_image(cp, &hw, &hh)
		full = got == 1
		v.hires_asked, v.hires_held = true, true
		anim |= got == 0
	}
	old := clip_push(dl, vp)
	radius: f32 = pic_zoomed(&v.pic) ? 0 : 4
	if full {
		draw_push(dl, Quad{x = ir.x, y = ir.y, w = ir.w, h = ir.h, r = 1, g = 1, b = 1, a = 1, corner_radius = radius, kind = 14, u1 = 1, v1 = 1})
		draw_rect(dl, ir, {}, radius, th.border, 1)
	} else {
		draw_image_rect(dl, ir, u0, v0, u1, v1, radius, th.border, 1)
	}
	dl.clip = old

	foot := Rect{r.x, r.y + r.h - FV_PIC_FOOT, r.w, FV_PIC_FOOT}
	draw_rect(dl, Rect{foot.x, foot.y, foot.w, 1}, th.border)
	sb: [32]u8
	lbl := fmt.tprintf("%d × %d  ·  %s", int(iw), int(ih), fv_size_label(d.size, sb[:]))
	S :: f32(26)
	PCT_W :: f32(48)
	x := foot.x + foot.w - 10 - S
	by := foot.y + (foot.h - S) * 0.5
	v.pic_in_r = Rect{x, by, S, S}
	v.pic_pct_r = Rect{x - PCT_W, by, PCT_W, S}
	v.pic_out_r = Rect{x - PCT_W - S, by, S, S}
	z := pic_zoom(&v.pic)
	button :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, plus, on: bool, mx, my: f32, blocked: bool, label, key: string) {
		hov := on && !blocked && rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, 7)
		c := hov ? th.text : th.text_secondary
		if !on do c[3] *= 0.4
		cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
		draw_rect(dl, Rect{cx - 5, cy - 0.75, 10, 1.5}, c, 0.75)
		if plus do draw_rect(dl, Rect{cx - 0.75, cy - 5, 1.5, 10}, c, 0.75)
		tip_hov(hov, r, label, key)
	}
	button(dl, th, v.pic_out_r, false, z > 1.001, mx, my, blocked, tip_tr(.Tip_Zoom_Out), key_label("⌘−"))
	button(dl, th, v.pic_in_r, true, z < pic_max(&v.pic) - 0.001, mx, my, blocked, tip_tr(.Tip_Zoom_In), key_label("⌘+"))
	ph := !blocked && rect_contains(v.pic_pct_r, mx, my)
	if ph do draw_rect(dl, v.pic_pct_r, th.hover_fill, 7)
	draw_text_center(dl, fmt.tprintf("%d%%", int(math.round(v.pic.shown * w / iw * 100))), v.pic_pct_r, 12, ph ? th.text : th.text_secondary, .Tabular)
	tip_hov(ph, v.pic_pct_r, tip_tr(.Tip_Zoom_Fit), key_label("⌘0"))
	draw_text_ellipsized(dl, lbl, foot.x + 14, foot, max(0, v.pic_out_r.x - foot.x - 24), 12, th.text_muted, .Tabular)
	return
}

// Once a frame, after the panes: lets the full-size copy go when no picture asked for it.
fv_hires_settle :: proc() {
	if g_fv.hires_held && !g_fv.hires_asked {
		_ = diri_os_zoom_image(nil, nil, nil)
		g_fv.hires_held = false
	}
	g_fv.hires_asked = false
}

// The open picture takes the event: zooming, moving, + and −.
@(private = "file")
fv_pic_event :: proc(ev: Event) -> bool {
	v := &g_fv
	return v.doc != nil && v.doc.kind == .Image && pic_event(&v.pic, ev)
}

@(private = "file")
fv_draw_hex :: proc(dl: ^Draw_List, th: ^Theme, d: ^File_Doc, r: Rect, mx, my: f32, blocked: bool, dt: f32) -> bool {
	v := &g_fv
	v.text_r = r
	n := len(d.text)
	rows := (n + 15) / 16
	v.scroll.content_h = f32(rows) * FV_LINE_H + FV_TEXT_PAD * 2 + 30
	scroll_area_clamp(&v.scroll, r.h)
	anim := scroll_area_step(&v.scroll, r.h, dt)
	mw := measure_text("0", DIFF_CODE_PT, .Mono)
	old := clip_push(dl, r)
	sb: [32]u8
	is_bin := fd_looks_binary(d.text)
	head := fmt.tprintf(is_bin ? "Binary file, %s" : "File too large to edit, %s", fv_size_label(d.size, sb[:]))
	if i64(n) < d.size do head = fmt.tprintf("%s (first %s shown)", head, fv_size_label(i64(n), sb[:]))
	draw_text_ellipsized(dl, head, r.x + 16, Rect{r.x, r.y + 6 - scroll_shown(&v.scroll), r.w, 22}, r.w - 32, 11.5, th.text_muted)
	top := r.y + 30 + FV_TEXT_PAD
	first := max(0, int((scroll_shown(&v.scroll) - 30) / FV_LINE_H))
	last := min(rows, first + int(r.h / FV_LINE_H) + 2)
	hexd := "0123456789abcdef"
	for row in first ..< last {
		y := top + f32(row) * FV_LINE_H - scroll_shown(&v.scroll)
		base := row * 16
		ob: [16]u8
		draw_text(dl, fmt.bprintf(ob[:], "%08x", base), r.x + 16, y + FV_LINE_H * 0.5 + DIFF_CODE_PT * 0.35, DIFF_CODE_PT, th.text_muted, .Mono)
		hb: [16 * 3 + 2]u8
		ab: [16]u8
		k := 0
		cnt := min(16, n - base)
		for i in 0 ..< 16 {
			if i == 8 {
				hb[k] = ' '
				k += 1
			}
			if i < cnt {
				b := d.text[base + i]
				hb[k], hb[k + 1] = hexd[b >> 4], hexd[b & 15]
				ab[i] = (b >= 0x20 && b < 0x7F) ? b : '.'
			} else {
				hb[k], hb[k + 1] = ' ', ' '
			}
			hb[k + 2] = ' '
			k += 3
		}
		bl := y + FV_LINE_H * 0.5 + DIFF_CODE_PT * 0.35
		draw_text(dl, string(hb[:k]), r.x + 16 + mw * 10, bl, DIFF_CODE_PT, th.text, .Mono)
		draw_text(dl, string(ab[:cnt]), r.x + 16 + mw * (10 + 50), bl, DIFF_CODE_PT, th.text_secondary, .Mono)
	}
	dl.clip = old
	anim |= draw_overlay_scrollbar(dl, r, &v.scroll, mx, my, th, dt)
	return anim
}

@(private = "file")
fv_line_y :: #force_inline proc(r: Rect, line: i32, off: f32) -> f32 {
	return r.y + FV_TEXT_PAD + f32(line) * FV_LINE_H - off
}

@(private = "file")
fv_draw_editor :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, d: ^File_Doc, r: Rect, mx, my: f32, focused, blocked: bool, dt: f32, out_ime_rect: ^[4]f32) -> (anim: bool) {
	v := &g_fv
	v.text_r = r
	fv_marks_refresh()
	n := fd_line_count(d)
	mw := measure_text("0", DIFF_CODE_PT, .Mono)
	nw := measure_text("0", DIFF_NUM_PT, .Mono)
	v.mw = mw
	digits := max(3, len(fmt.tprintf("%d", n)))
	gutter := f32(digits) * nw + 36
	code_x := r.x + gutter
	v.code_x = code_x
	code_w := max(0, r.w - gutter - 10)
	v.scroll.content_h = f32(n) * FV_LINE_H + FV_TEXT_PAD * 2 + max(0, r.h * 0.5)
	scroll_area_clamp(&v.scroll, r.h)
	anim |= scroll_area_step(&v.scroll, r.h, dt)
	max_h := max(0, f32(d.max_len) * mw - code_w + mw * 4)
	v.hscroll = clamp(v.hscroll, 0, max_h)
	if v.dragging && !app.mouse_down do v.dragging = false
	if v.dragging && app.mouse_down && r.h > 0 && (my < r.y || my > r.y + r.h) {
		vel := drag_edge_autoscroll_velocity(r, my, 24.0)
		if vel != 0 {
			v.scroll.offset += vel * dt
			scroll_area_clamp(&v.scroll, r.h)
			fv_drag_extend(d, mx, clamp(my, r.y, r.y + r.h - 1))
			anim = true
		}
	}
	dc := diff_colors(th)
	ed_focus := focused && v.focus == .Editor && !blocked

	old := clip_push(dl, r)
	first := max(0, i32((scroll_shown(&v.scroll) - FV_TEXT_PAD) / FV_LINE_H))
	last := min(n, first + i32(r.h / FV_LINE_H) + 2)
	lo, hi, has_sel := fd_sel(d)
	// Find hits on screen.
	fv_find_refresh()
	ql := i32(v.find_q_len)
	toks := make([dynamic]Syn_Span, 0, 32, context.temp_allocator)
	for li in first ..< last {
		y := fv_line_y(r, li, scroll_shown(&v.scroll))
		s := fd_line(d, li)
		is_cur := li == d.cur.line
		if is_cur && !has_sel do draw_rect(dl, Rect{r.x, y, r.w, FV_LINE_H}, Color{th.text[0], th.text[1], th.text[2], th.dark ? 0.04 : 0.035})
		// Selection on this line.
		if has_sel && li >= lo.line && li <= hi.line {
			c0 := li == lo.line ? dv_col_of(s, int(lo.col)) : 0
			c1 := li == hi.line ? dv_col_of(s, int(hi.col)) : dv_col_of(s, len(s)) + 1
			x0 := code_x + f32(c0) * mw - v.hscroll
			x1 := code_x + f32(c1) * mw - v.hscroll
			rx0 := max(x0, code_x - 2)
			if x1 > rx0 do draw_rect(dl, Rect{rx0, y, x1 - rx0, FV_LINE_H}, dc.sel_bg, 3)
		}
		// Find hits.
		if v.find_open && ql > 0 && v.find_doc == d {
			k := fv_first_hit_on_line(li)
			for ; k >= 0 && k < len(v.find_hits) && v.find_hits[k].line == li; k += 1 {
				h := v.find_hits[k]
				c0 := dv_col_of(s, int(h.col))
				c1 := dv_col_of(s, int(h.col + ql))
				hc := k == v.find_cur ? Color{1.0, 0.78, 0.2, 0.55} : Color{1.0, 0.78, 0.2, 0.22}
				draw_rect(dl, Rect{code_x + f32(c0) * mw - v.hscroll, y + 1, f32(c1 - c0) * mw, FV_LINE_H - 2}, hc, 3)
			}
		}
		// Gutter: change bar and number.
		if mk, ok := v.marks[li + 1]; ok {
			draw_rect(dl, Rect{r.x + 4, y + 1, 3, FV_LINE_H - 2}, mk == 'A' ? dc.add_fg : fv_status_color(th, 'M'), 1.5)
		}
		nb: [16]u8
		ns := fmt.bprintf(nb[:], "%d", li + 1)
		draw_text(dl, ns, r.x + gutter - 22 - f32(len(ns)) * nw, y + FV_LINE_H * 0.5 + DIFF_NUM_PT * 0.35, DIFF_NUM_PT, is_cur ? th.text_secondary : th.text_muted, .Mono)
		// Code.
		clear(&toks)
		if len(s) <= FV_TOKENIZE_MAX do _ = syn_tokenize_line(d.lang, s, d.states[li], &toks)
		dv_draw_code(dl, th, &dc, s, toks[:], nil, {}, code_x, y, code_w, FV_LINE_H, v.hscroll, mw, th.text)
	}
	// Caret (and text being composed by an input method).
	if ed_focus && d.cur.line >= first && d.cur.line < last {
		s := fd_line(d, d.cur.line)
		cx := code_x + f32(dv_col_of(s, int(d.cur.col))) * mw - v.hscroll
		cy := fv_line_y(r, d.cur.line, scroll_shown(&v.scroll))
		if v.marked_len > 0 {
			m := string(v.marked[:v.marked_len])
			mw2 := measure_text(m, DIFF_CODE_PT, .Mono)
			draw_rect(dl, Rect{cx, cy + 1, mw2, FV_LINE_H - 2}, th.surfaces[th.dark ? 3 : 1])
			draw_text(dl, m, cx, cy + FV_LINE_H * 0.5 + DIFF_CODE_PT * 0.35, DIFF_CODE_PT, th.text, .Mono)
			draw_rect(dl, Rect{cx, cy + FV_LINE_H - 3, mw2, 1}, th.text)
			cx += mw2
		}
		if cx >= code_x - 1 && caret_visible(cx, cy + 2, 2, FV_LINE_H - 4) do draw_rect(dl, Rect{cx, cy + 2, 2, FV_LINE_H - 4}, th.text, 1)
		if out_ime_rect != nil do out_ime_rect^ = {cx, cy + 2, 2, FV_LINE_H - 4}
	}
	// Gutter quote affordance on selection end or hovered line.
	v.gutter_q_r = {}
	v.gutter_q_ln = -1
	if !v.quote_open && !v.dragging && !blocked {
		ql_line: i32 = -1
		if has_sel {
			ql_line = (hi.col == 0 && hi.line > lo.line) ? hi.line - 1 : hi.line
		} else if rect_contains(r, mx, my) && !(v.find_open && rect_contains(v.find_r, mx, my)) {
			hl := i32(math.floor((my - r.y - FV_TEXT_PAD + scroll_shown(&v.scroll)) / FV_LINE_H))
			if hl >= first && hl < last do ql_line = hl
		}
		if ql_line >= first && ql_line < last {
			qy := fv_line_y(r, ql_line, scroll_shown(&v.scroll))
			v.gutter_q_r = Rect{code_x - 18, qy + 2, 16, 16}
			v.gutter_q_ln = ql_line
			qh := rect_contains(v.gutter_q_r, mx, my)
			if qh || has_sel {
				draw_rect(dl, v.gutter_q_r, qh ? th.primary_bg : Color{dc.sel_bg[0], dc.sel_bg[1], dc.sel_bg[2], 0.9}, 4)
				draw_plus_icon(dl, v.gutter_q_r.x + 8, v.gutter_q_r.y + 8, qh ? th.primary_fg : th.text, 3.6)
				tip_hov(qh, v.gutter_q_r, tip_tr(.Tip_Quote_Lines), "⇧⌘L")
			}
		}
	}
	dl.clip = old
	if v.find_open do fv_draw_find_bar(dl, th, app, r, mx, my, focused, blocked, out_ime_rect)
	if v.quote_open do fv_draw_quote_bar(dl, th, app, r, mx, my, focused, blocked, out_ime_rect)
	anim |= draw_overlay_scrollbar(dl, r, &v.scroll, mx, my, th, dt)
	return
}

// ── File guard & quote-to-prompt helpers ────────────────────────────────────

// Clean notice for binary or oversized (> limit) files; "" when safe to view as text.
file_view_guard_notice :: proc(data: []u8, size: i64, limit: i64 = DIFF_FILE_MAX_BYTES, allocator := context.temp_allocator) -> string {
	sb: [32]u8
	if fd_looks_binary(data) {
		return fmt.aprintf("Binary file (%s)", fv_size_label(size, sb[:]), allocator = allocator)
	}
	if size > limit {
		return fmt.aprintf("File too large (%s)", fv_size_label(size, sb[:]), allocator = allocator)
	}
	return ""
}

file_quote_fence_lang :: proc(path: string) -> string {
	switch syn_lang_for_path(path) {
	case .Odin:     return "odin"
	case .Rust:     return "rust"
	case .Go:       return "go"
	case .JS:
		if strings.has_suffix(path, ".ts") || strings.has_suffix(path, ".tsx") do return "ts"
		return "js"
	case .Swift:    return "swift"
	case .Zig:      return "zig"
	case .Python:   return "python"
	case .Shell:    return "sh"
	case .Ruby:     return "ruby"
	case .Lua:      return "lua"
	case .SQL:      return "sql"
	case .Json:     return "json"
	case .Css:      return "css"
	case .Html:     return "html"
	case .Markdown: return "md"
	case .C:        return "c"
	case .Config, .None:
		return ""
	}
	return ""
}

// Formats a workspace file line-range quote for composer_quote_add.
// `loc` is "path:12" or "path:12-18"; `quote_md` is the fenced code block (displayed cleanly under
// "Quoting <loc>" without repeating the location), while `prefix` carries "`path:12-18`" into the
// serialized prompt sent to the agent.
file_quote_format :: proc(rel_path: string, line_start, line_end: i32, code: string, allocator := context.temp_allocator) -> (loc, quote_md: string) {
	lo, hi := min(line_start, line_end), max(line_start, line_end)
	if lo <= 0 do lo = 1
	if hi < lo do hi = lo
	if lo == hi {
		loc = fmt.aprintf("%s:%d", rel_path, lo, allocator = allocator)
	} else {
		loc = fmt.aprintf("%s:%d-%d", rel_path, lo, hi, allocator = allocator)
	}
	trimmed := strings.trim_right(code, "\r\n")
	fence := strings.contains(trimmed, "```") ? "````" : "```"
	lang := file_quote_fence_lang(rel_path)
	quote_md = fmt.aprintf("%s%s\n%s\n%s", fence, lang, trimmed, fence, allocator = allocator)
	return
}

// Extracts the 1-based line range and text for quoting: current selection if any, else `fallback_line` (0-based).
file_quote_selection_lines :: proc(d: ^File_Doc, fallback_line: i32 = -1, allocator := context.temp_allocator) -> (line_start, line_end: i32, code: string, ok: bool) {
	if d == nil || d.kind != .Text || fd_line_count(d) == 0 do return 0, 0, "", false
	lo, hi, has := fd_sel(d)
	if has {
		end_ln := hi.line
		if hi.col == 0 && hi.line > lo.line do end_ln = hi.line - 1
		if lo.line == end_ln && hi.line == lo.line {
			return lo.line + 1, end_ln + 1, fd_text_range(d, lo, hi, allocator), true
		}
		sb := strings.builder_make(allocator)
		for l in lo.line ..= end_ln {
			if l > lo.line do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, fd_line(d, l))
		}
		return lo.line + 1, end_ln + 1, strings.to_string(sb), true
	}
	ln := fallback_line >= 0 ? clamp(fallback_line, 0, fd_line_count(d) - 1) : clamp(d.cur.line, 0, fd_line_count(d) - 1)
	return ln + 1, ln + 1, strings.clone(fd_line(d, ln), allocator), true
}

// Drops a file line-range quote + optional note into the active session's composer and focuses it.
fv_send_quote_to_composer :: proc(app: ^App_State, rel_path: string, line_start, line_end: i32, code, note: string) -> bool {
	if len(rel_path) == 0 || len(strings.trim_space(code)) == 0 do return false
	loc, md := file_quote_format(rel_path, line_start, line_end, code, context.temp_allocator)
	prefix := fmt.tprintf("`%s`", loc)
	_ = diff_view_show_source(app)
	if !composer_quote_add(md, loc, true, prefix, app) do return false // once its chat is shown: each has its own draft (thread_drafts.odin)
	trimmed_note := strings.trim_space(note)
	if len(trimmed_note) > 0 {
		f := &app.composer_field
		if f.len > 0 && f.buf[f.len - 1] != '\n' do _ = field_append_text(f, "\n", true)
		_ = field_append_text(f, trimmed_note, true)
	}
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

fv_quote_begin :: proc(fallback_line: i32 = -1) {
	v := &g_fv
	d := v.doc
	if !fv_editing(d) do return
	lo, hi, code, ok := file_quote_selection_lines(d, fallback_line, context.temp_allocator)
	if !ok do return
	changes_own(&v.quote_long, fv_rel(d))
	v.quote_lo, v.quote_hi = lo, hi
	if v.quote_code == nil do v.quote_code = make([dynamic]u8, 0, len(code), runtime.heap_allocator())
	clear(&v.quote_code)
	append(&v.quote_code, ..transmute([]u8)code)
	v.quote_field.ext = v.quote_store[:]
	field_clear(&v.quote_field)
	v.quote_open = true
	v.focus = .Quote
}

fv_quote_cancel :: proc() {
	v := &g_fv
	v.quote_open = false
	changes_own(&v.quote_long,"")
	field_clear(&v.quote_field)
	if v.focus == .Quote do v.focus = .Editor
}

fv_quote_commit :: proc(app: ^App_State) {
	v := &g_fv
	if !v.quote_open do return
	rel := v.quote_long
	code := string(v.quote_code[:])
	note := field_str(&v.quote_field)
	_ = fv_send_quote_to_composer(app, rel, v.quote_lo, v.quote_hi, code, note)
	v.quote_open = false
	changes_own(&v.quote_long,"")
	field_clear(&v.quote_field)
	v.focus = .Editor
}

@(private = "file")
fv_draw_quote_bar :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, vp: Rect, mx, my: f32, focused, blocked: bool, out_ime: ^[4]f32) {
	v := &g_fv
	w := min(f32(460), vp.w - 24)
	if w < 220 || vp.h < 90 {
		v.quote_r = {}
		return
	}
	h := f32(76)
	// Anchor cleanly below the quoted line, clamped inside the viewport.
	y_want := fv_line_y(vp, v.quote_hi, scroll_shown(&v.scroll)) + 6
	y := clamp(y_want, vp.y + 10, max(vp.y + 10, vp.y + vp.h - h - 12))
	r := Rect{vp.x + min(f32(60), max(12, vp.w - w - 12)), y, w, h}
	v.quote_r = r
	fq_glass := glass_enabled() && !glass_workspace_covered()
	fq_tok: Glass_Token
	if fq_glass {
		fq_tok = glass_surface_begin(dl, GLASS_ID_FIND_BAR, r, 9.0)
	} else {
		draw_surface(dl, r, 3, 9.0, th, 2)
	}
	defer if fq_glass do glass_surface_end(dl, fq_tok)

	loc, _ := file_quote_format(v.quote_long, v.quote_lo, v.quote_hi, "", context.temp_allocator)
	draw_text_ellipsized(dl, loc, r.x + 12, Rect{r.x, r.y + 6, r.w - 24, 18}, r.w - 24, 11.5, th.text_muted, .Mono)

	bh := f32(26)
	by := r.y + r.h - bh - 10
	ok_w := measure_text("Quote to prompt", 12.0, .Regular) + 22
	ca_w := measure_text("Cancel", 12.0, .Regular) + 18
	v.quote_ok_r = Rect{r.x + r.w - 10 - ok_w, by, ok_w, bh}
	v.quote_cancel_r = Rect{v.quote_ok_r.x - 6 - ca_w, by, ca_w, bh}
	oh := !blocked && rect_contains(v.quote_ok_r, mx, my)
	if !skin_draw_button(dl, v.quote_ok_r, 13, th, .Primary, oh, false, -1.0) {
		draw_rect(dl, v.quote_ok_r, oh ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
	}
	draw_text_center(dl, "Quote to prompt", v.quote_ok_r, 12.0, skin_primary_btn_fg(th), .Regular)
	ch := !blocked && rect_contains(v.quote_cancel_r, mx, my)
	ca_skin := skin_draw_button(dl, v.quote_cancel_r, 13, th, .Secondary, ch, false, -1.0)
	if !ca_skin && ch do draw_rect(dl, v.quote_cancel_r, th.hover_fill, 13)
	draw_text_center(dl, "Cancel", v.quote_cancel_r, 12.0, ca_skin ? th.text : (ch ? th.text : th.text_secondary), .Regular)

	v.quote_field_r = Rect{r.x + 10, by, max(40, v.quote_cancel_r.x - 8 - (r.x + 10)), bh}
	on := focused && v.focus == .Quote && !blocked
	if !skin_draw_input_well(dl, v.quote_field_r, 6, th, on) {
		draw_rect(dl, v.quote_field_r, th.hover_fill, 6, on ? th.border_strong : th.border, 1)
	}
	_ = ff_line_draw(dl, Rect{v.quote_field_r.x + 8, v.quote_field_r.y, max(10, v.quote_field_r.w - 16), v.quote_field_r.h}, &v.quote_field, "Optional note", on, th, &v.ime_quote, 12.5)
	if on && out_ime != nil do out_ime^ = v.ime_quote
}

// ── Find in file ─────────────────────────────────────────────────────────────

@(private = "file")
fv_find_refresh :: proc() {
	v := &g_fv
	d := v.doc
	if d == nil || !v.find_open do return
	q := field_str(&v.find)
	if v.find_doc == d && v.find_ver == d.version && string(v.find_q[:v.find_q_len]) == q do return
	v.find_doc = d
	v.find_ver = d.version
	v.find_q_len = copy(v.find_q[:], q)
	if v.find_hits == nil do v.find_hits = make([dynamic]Fd_Pos, 0, 64, runtime.heap_allocator())
	fd_find_all(d, q, &v.find_hits)
	// The current hit: the first at or after the caret.
	v.find_cur = -1
	for h, i in v.find_hits {
		if !fd_pos_less(h, fd_sel_lo(d)) {
			v.find_cur = i
			break
		}
	}
	if v.find_cur < 0 && len(v.find_hits) > 0 do v.find_cur = 0
}

fd_sel_lo :: proc(d: ^File_Doc) -> Fd_Pos {
	lo, _, _ := fd_sel(d)
	return lo
}

@(private = "file")
fv_first_hit_on_line :: proc(line: i32) -> int {
	h := g_fv.find_hits[:]
	lo, hi := 0, len(h)
	for lo < hi {
		mid := (lo + hi) / 2
		if h[mid].line < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(h) && h[lo].line == line do return lo
	return -1
}

fv_find_go :: proc(dir: int) {
	v := &g_fv
	d := v.doc
	fv_find_refresh()
	if d == nil || len(v.find_hits) == 0 do return
	if v.find_cur < 0 {
		v.find_cur = 0
	} else {
		v.find_cur = (v.find_cur + dir + len(v.find_hits)) % len(v.find_hits)
	}
	h := v.find_hits[v.find_cur]
	d.anc = h
	d.cur = Fd_Pos{h.line, h.col + i32(v.find_q_len)}
	d.want_col = -1
	fv_ensure_visible(center = true)
}

fv_find_open :: proc(app: ^App_State) {
	v := &g_fv
	if v.doc == nil || v.doc.kind != .Text do return
	fr_set(v.doc, false)
	if !v.find_open {
		v.find_open = true
		v.find_doc = nil
	}
	if lo, hi, has := fd_sel(v.doc); has && lo.line == hi.line {
		field_clear(&v.find)
		_ = field_append_text(&v.find, fd_text_range(v.doc, lo, hi), false)
	}
	_, _ = edit_field_apply(&v.find, .Select_All, false, nil, 0)
	v.focus = .Find
}

fv_find_close :: proc() {
	g_fv.find_open = false
	if g_fv.focus == .Find do g_fv.focus = .Editor
}

@(private = "file")
fv_draw_find_bar :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, vp: Rect, mx, my: f32, focused, blocked: bool, out_ime: ^[4]f32) {
	v := &g_fv
	w := min(f32(320), vp.w - 24)
	if w < 180 {
		v.find_r = {}
		return
	}
	h := f32(34)
	r := Rect{vp.x + vp.w - w - 16, vp.y + 8, w, h}
	v.find_r = r
	ff_glass := glass_enabled() && !glass_workspace_covered()
	ff_tok: Glass_Token
	if ff_glass {
		ff_tok = glass_surface_begin(dl, GLASS_ID_FIND_BAR, r, 9.0)
	} else {
		draw_surface(dl, r, 3, 9.0, th, 2)
	}
	defer if ff_glass do glass_surface_end(dl, ff_tok)
	bs := f32(24)
	cy := r.y + h * 0.5
	v.find_close_r = Rect{r.x + r.w - 6 - bs, cy - bs * 0.5, bs, bs}
	v.find_next_r = Rect{v.find_close_r.x - 2 - bs, v.find_close_r.y, bs, bs}
	v.find_prev_r = Rect{v.find_next_r.x - 2 - bs, v.find_close_r.y, bs, bs}
	total := len(v.find_hits)
	label := ""
	if len(field_str(&v.find)) > 0 {
		label = total == 0 ? tr(app.locale, .No_Matches) : fmt.tprintf(tr(app.locale, .Find_Count), max(v.find_cur + 1, 1), total)
	}
	lw := len(label) > 0 ? measure_text(label, 12.0, .Regular) : 0
	lx := v.find_prev_r.x - 8 - lw
	if len(label) > 0 do draw_text_centered_y(dl, label, lx, Rect{lx, r.y, lw + 2, h}, 12.0, th.text_muted, .Regular)
	fx := r.x + 12
	v.find_field_r = Rect{fx, r.y, max(20, lx - 10 - fx), h}
	on := focused && v.focus == .Find && !blocked
	_ = ff_line_draw(dl, v.find_field_r, &v.find, tr(app.locale, .Find_Placeholder), on, th, &v.ime_find, 13.0)
	if on && out_ime != nil do out_ime^ = v.ime_find
	buttons := [3]struct { r: Rect, icon: UI_Icon, tip: Str_Id, key: string, on: bool }{
		{v.find_prev_r, .Chevron_Up, .Find_Previous, "⇧⌘G", total > 0},
		{v.find_next_r, .Chevron_Down, .Find_Next, "⌘G", total > 0},
		{v.find_close_r, .X_Close, .Find_Close, "Esc", true},
	}
	for b, i in buttons {
		hov := !blocked && rect_contains(b.r, mx, my)
		if hov && b.on do draw_rect(dl, b.r, th.hover_fill, 6.0)
		col := b.on ? (hov ? th.text : th.text_secondary) : th.text_muted
		draw_ui_icon(dl, b.icon, b.r.x + b.r.w * 0.5, b.r.y + b.r.h * 0.5, 13.0, col)
		tip(b.r, tr(app.locale, b.tip), key_label(b.key), 9200 + i, blocked)
	}
}

// ── Editor input ─────────────────────────────────────────────────────────────

// Keeps the caret on screen. `center` scrolls it to the middle when it is off screen.
fv_ensure_visible :: proc(center := false) {
	v := &g_fv
	d := v.doc
	r := v.text_r
	if d == nil || r.h <= 0 do return
	y := FV_TEXT_PAD + f32(d.cur.line) * FV_LINE_H
	if y < v.scroll.offset || y + FV_LINE_H > v.scroll.offset + r.h - 8 {
		if center {
			v.scroll.offset = max(0, y - r.h * 0.4)
		} else if y < v.scroll.offset {
			v.scroll.offset = max(0, y - FV_TEXT_PAD)
		} else {
			v.scroll.offset = y + FV_LINE_H - r.h + 8 + FV_TEXT_PAD
		}
	}
	scroll_area_clamp(&v.scroll, r.h)
	if v.mw > 0 {
		cw := r.w - (v.code_x - r.x) - 10
		x := f32(dv_col_of(fd_line(d, d.cur.line), int(d.cur.col))) * v.mw
		if x < v.hscroll + v.mw {
			v.hscroll = max(0, x - v.mw * 4)
		} else if x > v.hscroll + cw - v.mw * 2 {
			v.hscroll = x - cw + v.mw * 6
		}
	}
}

@(private = "file")
fv_line_bounds :: proc(d: ^File_Doc, line: i32) -> (a, b: Fd_Pos) {
	a = Fd_Pos{line, 0}
	b = line + 1 < fd_line_count(d) ? Fd_Pos{line + 1, 0} : Fd_Pos{line, i32(len(fd_line(d, line)))}
	return
}

@(private = "file")
fv_drag_extend :: proc(d: ^File_Doc, x, y: f32) {
	v := &g_fv
	p := fv_pos_at(x, y)
	switch v.drag_mode {
	case 1:
		wa, wb := fd_word_at(d, p)
		if fd_pos_less(wa, v.drag_anc_lo) {
			d.anc = v.drag_anc_hi
			d.cur = wa
		} else {
			d.anc = v.drag_anc_lo
			d.cur = fd_pos_less(wb, v.drag_anc_hi) ? v.drag_anc_hi : wb
		}
	case 2:
		la, lb := fv_line_bounds(d, p.line)
		if fd_pos_less(la, v.drag_anc_lo) {
			d.anc = v.drag_anc_hi
			d.cur = la
		} else {
			d.anc = v.drag_anc_lo
			d.cur = fd_pos_less(lb, v.drag_anc_hi) ? v.drag_anc_hi : lb
		}
	case:
		d.cur = p
	}
}

@(private = "file")
fv_pos_at :: proc(x, y: f32) -> Fd_Pos {
	v := &g_fv
	d := v.doc
	n := fd_line_count(d)
	line := i32(math.floor((y - v.text_r.y - FV_TEXT_PAD + scroll_shown(&v.scroll)) / FV_LINE_H))
	if line < 0 do return Fd_Pos{0, 0}
	if line >= n do return Fd_Pos{n - 1, i32(len(fd_line(d, n - 1)))}
	col := (x - v.code_x + v.hscroll) / max(1, v.mw)
	return Fd_Pos{line, fd_col_to_byte(fd_line(d, line), max(0, col))}
}

@(private = "file")
fv_move :: proc(d: ^File_Doc, p: Fd_Pos, extend: bool, keep_want := false) {
	d.cur = fd_clamp(d, p)
	if !extend do d.anc = d.cur
	if !keep_want do d.want_col = -1
	fv_ensure_visible()
}

@(private = "file")
fv_vertical :: proc(d: ^File_Doc, dl: i32, extend: bool) {
	if d.want_col < 0 do d.want_col = i32(dv_col_of(fd_line(d, d.cur.line), int(d.cur.col)))
	nl := d.cur.line + dl
	n := fd_line_count(d)
	if nl < 0 {
		fv_move(d, Fd_Pos{0, 0}, extend, true)
		return
	}
	if nl >= n {
		fv_move(d, Fd_Pos{n - 1, i32(len(fd_line(d, n - 1)))}, extend, true)
		return
	}
	fv_move(d, Fd_Pos{nl, fd_col_to_byte(fd_line(d, nl), f32(d.want_col))}, extend, true)
}

@(private = "file")
fv_copy :: proc(d: ^File_Doc, cut: bool, now: f64) {
	lo, hi, has := fd_sel(d)
	txt := ""
	if has {
		txt = fd_text_range(d, lo, hi)
	} else {
		// No selection: the whole line.
		txt = strings.concatenate({fd_line(d, d.cur.line), "\n"}, context.temp_allocator)
	}
	if len(txt) > 0 do diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
	if !cut || d.read_only do return
	if has {
		_ = fd_apply(d, lo, hi, "", .Other, now)
	} else {
		n := fd_line_count(d)
		l := d.cur.line
		if l + 1 < n {
			_ = fd_apply(d, Fd_Pos{l, 0}, Fd_Pos{l + 1, 0}, "", .Other, now)
		} else if l > 0 {
			_ = fd_apply(d, Fd_Pos{l - 1, i32(len(fd_line(d, l - 1)))}, Fd_Pos{l, i32(len(fd_line(d, l)))}, "", .Other, now)
		} else {
			_ = fd_apply(d, Fd_Pos{0, 0}, Fd_Pos{0, i32(len(fd_line(d, 0)))}, "", .Other, now)
		}
	}
	fv_ensure_visible()
}

@(private = "file")
fv_paste :: proc(d: ^File_Doc, now: f64) {
	n := diri_os_clipboard_text_len()
	if n <= 0 do return
	buf := make([]u8, int(n) + 1, context.temp_allocator)
	got := diri_os_clipboard_get(raw_data(buf), i32(len(buf)))
	if got <= 0 do return
	fd_insert(d, string(buf[:got]), .Other, now)
	fv_ensure_visible()
}

// Keys for the editor (the pane has focus and the editor is the focused part).
@(private = "file")
fv_editor_key :: proc(app: ^App_State, ev: Event) -> bool {
	v := &g_fv
	d := v.doc
	if !fv_editing(d) do return false
	now := f64(app.elapsed_sec)
	cmd := (ev.mods & MOD_CMD) != 0
	alt := (ev.mods & MOD_ALT) != 0
	shift := (ev.mods & MOD_SHIFT) != 0
	ro := d.read_only
	#partial switch ev.key {
	case .Left, .Right:
		lo, hi, has := fd_sel(d)
		left := ev.key == .Left
		if has && !shift && !cmd && !alt {
			fv_move(d, left ? lo : hi, false)
			return true
		}
		p := d.cur
		s := fd_line(d, p.line)
		switch {
		case cmd:
			if left {
				ws := i32(len(fd_leading_ws(s)))
				p.col = p.col > ws || p.col == 0 ? ws : 0 // smart home
			} else {
				p.col = i32(len(s))
			}
		case alt:
			p = left ? fd_word_left(d, p) : fd_word_right(d, p)
		case left:
			if p.col > 0 {
				p.col = fd_prev_col(s, p.col)
			} else if p.line > 0 {
				p = Fd_Pos{p.line - 1, i32(len(fd_line(d, p.line - 1)))}
			}
		case:
			if int(p.col) < len(s) {
				p.col = fd_next_col(s, p.col)
			} else if p.line + 1 < fd_line_count(d) {
				p = Fd_Pos{p.line + 1, 0}
			}
		}
		fv_move(d, p, shift)
		return true
	case .Up, .Down:
		up := ev.key == .Up
		if cmd {
			n := fd_line_count(d)
			fv_move(d, up ? Fd_Pos{0, 0} : Fd_Pos{n - 1, i32(len(fd_line(d, n - 1)))}, shift)
			return true
		}
		fv_vertical(d, up ? -1 : 1, shift)
		return true
	case .Page_Up, .Page_Down:
		page := max(1, i32(v.text_r.h / FV_LINE_H) - 2)
		v.scroll.offset += ev.key == .Page_Up ? -f32(page) * FV_LINE_H : f32(page) * FV_LINE_H
		fv_vertical(d, ev.key == .Page_Up ? -page : page, shift)
		return true
	case .Home:
		fv_move(d, cmd ? Fd_Pos{0, 0} : Fd_Pos{d.cur.line, 0}, shift)
		return true
	case .End:
		n := fd_line_count(d)
		fv_move(d, cmd ? Fd_Pos{n - 1, i32(len(fd_line(d, n - 1)))} : Fd_Pos{d.cur.line, i32(len(fd_line(d, d.cur.line)))}, shift)
		return true
	case .Escape:
		if v.find_open {
			fv_find_close()
			return true
		}
		d.anc = d.cur
		return true
	}
	if ro do return true
	#partial switch ev.key {
	case .Backspace, .Delete:
		lo, hi, has := fd_sel(d)
		if has {
			_ = fd_apply(d, lo, hi, "", .Other, now)
			fv_ensure_visible()
			return true
		}
		p := d.cur
		s := fd_line(d, p.line)
		if ev.key == .Backspace {
			a := p
			switch {
			case cmd:
				a.col = 0
			case alt:
				a = fd_word_left(d, p)
			case p.col == 0:
				if p.line == 0 do return true
				a = Fd_Pos{p.line - 1, i32(len(fd_line(d, p.line - 1)))}
			case:
				// Soft tabs: one level of spaces at a time inside the indentation.
				ws := fd_leading_ws(s)
				if d.indent != "\t" && int(p.col) <= len(ws) && p.col > 0 && strings.trim_left(s[:p.col], " ") == "" {
					step := i32(len(d.indent))
					back := p.col % step
					if back == 0 do back = step
					a.col = p.col - back
				} else {
					a.col = fd_prev_col(s, p.col)
				}
			}
			_ = fd_apply(d, a, p, "", .Back, now)
		} else {
			b := p
			switch {
			case cmd:
				b.col = i32(len(s))
			case alt:
				b = fd_word_right(d, p)
			case int(p.col) >= len(s):
				if p.line + 1 >= fd_line_count(d) do return true
				b = Fd_Pos{p.line + 1, 0}
			case:
				b.col = fd_next_col(s, p.col)
			}
			_ = fd_apply(d, p, b, "", .Forward, now)
		}
		fv_ensure_visible()
		return true
	case .Enter:
		if v.marked_len > 0 do return true
		fd_newline(d, now)
		fv_ensure_visible()
		return true
	case .Tab:
		lo, hi, has := fd_sel(d)
		if (has && lo.line != hi.line) || shift {
			fd_indent_lines(d, shift, now)
		} else {
			ind := d.indent
			if ind != "\t" {
				// Spaces up to the next indent stop.
				col := dv_col_of(fd_line(d, lo.line), int(lo.col))
				n := len(ind) - col % len(ind)
				ind = strings.repeat(" ", n, context.temp_allocator)
			}
			fd_insert(d, ind, .Type, now)
		}
		fv_ensure_visible()
		return true
	}
	return false
}

// ⌘ shortcuts inside the Files view. Returns true when consumed.
@(private = "file")
fv_cmd_key :: proc(app: ^App_State, ev: Event) -> bool {
	v := &g_fv
	d := v.doc
	now := f64(app.elapsed_sec)
	shift := (ev.mods & MOD_SHIFT) != 0
	text_doc := d != nil && d.kind == .Text
	in_field := v.focus == .Filter || v.focus == .Find || v.focus == .Quote
	#partial switch ev.key {
	case .S:
		if text_doc do _ = fv_save()
		return true
	case .L:
		if shift && text_doc {
			fv_quote_begin()
			return true
		}
	case .F:
		if shift do return false
		if text_doc {
			fv_find_open(app)
		} else {
			v.focus = .Filter
			_, _ = edit_field_apply(&v.filter, .Select_All, false, nil, 0)
		}
		return true
	case .G:
		if !text_doc do return false
		if !v.find_open do fv_find_open(app)
		fv_find_go(shift ? -1 : 1)
		return true
	}
	if in_field {
		f := v.focus == .Filter ? &v.filter : (v.focus == .Find ? &v.find : &v.quote_field)
		h := field_history_for(f, i64(v.focus))
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			if _, changed := edit_field_apply(f, cmd, false, h, app.elapsed_sec); changed {
				field_history_sync(h, app.elapsed_sec)
			}
			return true
		}
		#partial switch ev.key {
		case .Left, .Right, .Backspace, .Delete, .Home, .End:
			_ = field_handle_event(f, ev)
			return true
		}
		return false
	}
	if d != nil && d.kind == .Image {
		if ev.key == .C && !shift && file_copy_picture(d.path) do return true
		return fv_pic_event(ev)
	}
	if fv_reading(d) && v.focus == .Editor {
		#partial switch ev.key {
		case .C:
			if shift do return false
			fr_copy(app)
			return true
		case .A:
			if shift do return false
			fr_select_all()
			return true
		case .Up:
			return fr_key(Event{kind = .Key_Down, key = .Home})
		case .Down:
			return fr_key(Event{kind = .Key_Down, key = .End})
		}
		return false
	}
	if !text_doc || v.focus != .Editor do return false
	#partial switch ev.key {
	case .C:
		if shift do return false
		fv_copy(d, false, now)
		return true
	case .X:
		fv_copy(d, true, now)
		return true
	case .V:
		if !d.read_only do fv_paste(d, now)
		return true
	case .A:
		if shift do return false
		n := fd_line_count(d)
		d.anc = Fd_Pos{0, 0}
		d.cur = Fd_Pos{n - 1, i32(len(fd_line(d, n - 1)))}
		return true
	case .Z:
		ok := shift ? fd_redo(d) : fd_undo(d)
		if ok do fv_ensure_visible()
		return true
	case .Slash:
		if !d.read_only {
			fd_toggle_comment(d, now)
			fv_ensure_visible()
		}
		return true
	case .Left, .Right, .Up, .Down, .Backspace, .Delete, .Home, .End:
		return fv_editor_key(app, ev)
	}
	return false
}

// Opens a file of the list that doesn't show here. False when it isn't there (any more).
fv_open_elsewhere :: proc(app: ^App_State, abs: string, as: File_Open_As) -> bool {
	info, err := os.stat(abs, context.temp_allocator)
	if err != nil || info.type != .Regular do return false
	return file_open_shown(app, abs, as, {})
}

// The file of the tree row under `y`, relative to the Files root; "" for a folder or no row.
@(private = "file")
fv_file_at :: proc(y: f32) -> string {
	v := &g_fv
	x := v.idx
	i := int((y - v.tree_r.y - 4 + scroll_shown(&v.tree_scroll)) / FV_ROW_H)
	if x == nil || i < 0 do return ""
	if fv_filtering() do return i < len(v.matches) ? x.paths[v.matches[i]] : ""
	if i >= len(v.rows) || x.tree.nodes[v.rows[i].node].entry < 0 do return ""
	return x.tree.nodes[v.rows[i].node].path
}

// Opens what the tree row `i` points at (file) or toggles it (folder).
// Pages, PDFs and videos open elsewhere (file_open.odin) unless `force_editor` (Option-click).
@(private = "file")
fv_activate_row :: proc(app: ^App_State, i: int, force_editor := false) -> (elsewhere: bool) {
	v := &g_fv
	x := v.idx
	if x == nil do return false
	if fv_filtering() {
		if i >= 0 && i < len(v.matches) {
			rel := x.paths[v.matches[i]]
			if as := file_open_as(rel, listed = true); !force_editor && as != .Files && fv_open_elsewhere(app, fv_abs_path(rel), as) do return true
			fv_open(rel)
		}
		return false
	}
	if i < 0 || i >= len(v.rows) do return false
	n := &x.tree.nodes[v.rows[i].node]
	v.tree_cur = i
	if n.entry < 0 {
		fv_toggle_dir(n.path)
	} else {
		if as := file_open_as(n.path, listed = true); !force_editor && as != .Files && fv_open_elsewhere(app, fv_abs_path(n.path), as) do return true
		fv_open(n.path)
	}
	return false
}

@(private = "file")
fv_tree_key :: proc(app: ^App_State, ev: Event) -> bool {
	v := &g_fv
	x := v.idx
	if x == nil do return false
	filtering := fv_filtering()
	if !filtering do fv_rows_refresh()
	count := filtering ? len(v.matches) : len(v.rows)
	move :: proc(i: int) {
		v := &g_fv
		count := fv_filtering() ? len(v.matches) : len(v.rows)
		v.tree_cur = clamp(i, 0, max(0, count - 1))
		y := f32(v.tree_cur) * FV_ROW_H
		h := v.tree_r.h - 8
		if y < v.tree_scroll.offset do v.tree_scroll.offset = y
		if y + FV_ROW_H > v.tree_scroll.offset + h do v.tree_scroll.offset = y + FV_ROW_H - h
	}
	#partial switch ev.key {
	case .Up:
		move(v.tree_cur - 1)
	case .Down:
		move(v.tree_cur + 1)
	case .Home:
		move(0)
	case .End:
		move(count - 1)
	case .Page_Up:
		move(v.tree_cur - int(v.tree_r.h / FV_ROW_H))
	case .Page_Down:
		move(v.tree_cur + int(v.tree_r.h / FV_ROW_H))
	case .Enter, .Space:
		ext := fv_activate_row(app, v.tree_cur, (ev.mods & MOD_ALT) != 0)
		if !ext && v.focus == .Filter && v.doc != nil && v.doc.kind == .Text do v.focus = .Editor
	case .Right, .Left:
		if filtering || v.tree_cur >= len(v.rows) do return false
		row := v.rows[v.tree_cur]
		n := &x.tree.nodes[row.node]
		open := n.entry < 0 && fv_dir_is_open(n.path)
		if ev.key == .Right {
			if n.entry < 0 && !open {
				fv_toggle_dir(n.path)
			} else {
				move(v.tree_cur + 1)
			}
		} else {
			if open {
				fv_toggle_dir(n.path)
			} else {
				// To the parent row.
				for k := v.tree_cur - 1; k >= 0; k -= 1 {
					if v.rows[k].depth < row.depth {
						move(k)
						break
					}
				}
			}
		}
	case:
		return false
	}
	return true
}

// Routes an event to the Files view. `focused`: the pane is the focused one.
fv_event :: proc(app: ^App_State, ev: Event, focused: bool) -> bool {
	v := &g_fv
	in_side := rect_contains(v.side_r, ev.x, ev.y)
	in_body := rect_contains(v.body_r, ev.x, ev.y)
	#partial switch ev.kind {
	case .Scroll:
		if in_side {
			scroll_area_wheel(&v.tree_scroll, ev.dy, v.tree_r.h, ev.phase)
			return true
		}
		if in_body {
			if fv_pic_event(ev) do return true
			if fv_reading(v.doc) && fr_wheel(ev) do return true
			scroll_area_wheel(&v.scroll, ev.dy, v.text_r.h, ev.phase)
			if abs(ev.dx) > 0.01 do v.hscroll = max(0, v.hscroll - ev.dx)
			return true
		}
		return false

	case .Magnify:
		return in_body && fv_pic_event(ev)

	case .Right_Mouse_Down:
		// A file's row, a picture, or a link in a formatted text: what can be done with the file.
		g_ctx_file = {}
		ctx_file_diff_clear()
		switch {
		case in_side && rect_contains(v.tree_r, ev.x, ev.y):
			if rel := fv_file_at(ev.y); len(rel) > 0 do ctx_file_set(fv_abs_path(rel), "")
			else do return true
		case in_body && v.doc != nil && v.doc.kind == .Image:
			ctx_file_set(v.doc.path, "")
		case in_body && fv_reading(v.doc):
			_ = fr_ctx_file(ev.x, ev.y)
		case v.doc != nil && rect_contains(v.path_r, ev.x, ev.y):
			ctx_file_set(v.doc.path, "")
		}
		g_ctx_file.menu = g_ctx_file.valid
		return g_ctx_file.valid

	case .Mouse_Down:
		if v.tb_read_r.w > 0 && rect_contains(v.tb_read_r, ev.x, ev.y) {
			fr_set(v.doc, !v.doc.reading)
			return true
		}
		if v.tb_quote_r.w > 0 && rect_contains(v.tb_quote_r, ev.x, ev.y) {
			fv_quote_begin()
			return true
		}
		if v.tb_find_r.w > 0 && rect_contains(v.tb_find_r, ev.x, ev.y) {
			if v.find_open do fv_find_close()
			else do fv_find_open(app)
			return true
		}
		if v.save_r.w > 0 && rect_contains(v.save_r, ev.x, ev.y) {
			_ = fv_save()
			return true
		}
		if v.open_r.w > 0 && rect_contains(v.open_r, ev.x, ev.y) && v.doc != nil {
			_ = file_open_external(v.doc.path)
			return true
		}
		if v.path_r.w > 0 && rect_contains(v.path_r, ev.x, ev.y) && v.side_r.w == 0 {
			v.tree_only = !v.tree_only
			return true
		}
		if rect_contains(v.filter_r, ev.x, ev.y) {
			v.focus = .Filter
			return true
		}
		if in_side {
			if scroll_area_pointer_down(&v.tree_scroll, v.tree_r, ev.x, ev.y) do return true
			if !rect_contains(v.tree_r, ev.x, ev.y) do return true
			i := int((ev.y - v.tree_r.y - 4 + scroll_shown(&v.tree_scroll)) / FV_ROW_H)
			if v.focus != .Filter do v.focus = .Tree
			_ = fv_activate_row(app, i, (ev.mods & MOD_ALT) != 0)
			if fv_filtering() do v.tree_cur = i
			return true
		}
		if !in_body do return false
		if v.quote_open && rect_contains(v.quote_r, ev.x, ev.y) {
			switch {
			case rect_contains(v.quote_ok_r, ev.x, ev.y):
				fv_quote_commit(app)
			case rect_contains(v.quote_cancel_r, ev.x, ev.y):
				fv_quote_cancel()
			case:
				v.focus = .Quote
			}
			return true
		}
		if v.find_open && rect_contains(v.find_r, ev.x, ev.y) {
			switch {
			case rect_contains(v.find_close_r, ev.x, ev.y):
				fv_find_close()
			case rect_contains(v.find_prev_r, ev.x, ev.y):
				fv_find_go(-1)
			case rect_contains(v.find_next_r, ev.x, ev.y):
				fv_find_go(1)
			case:
				v.focus = .Find
			}
			return true
		}
		if v.reload_r.w > 0 && rect_contains(v.reload_r, ev.x, ev.y) {
			if v.doc != nil do fv_reload(v.doc)
			return true
		}
		if v.notice_x_r.w > 0 && rect_contains(v.notice_x_r, ev.x, ev.y) {
			v.disk_changed = false
			if v.doc != nil {
				// Keep the edits: the next save overwrites; stop asking about this change.
				if info, err := os.stat(v.doc.path, context.temp_allocator); err == nil {
					v.doc.mtime = time.to_unix_nanoseconds(info.modification_time)
					v.doc.size = info.size
				}
			}
			return true
		}
		d := v.doc
		if d != nil && d.kind == .Image {
			v.focus = .Editor
			mid := [2]f32{v.pic.vp.x + v.pic.vp.w * 0.5, v.pic.vp.y + v.pic.vp.h * 0.5}
			switch {
			case rect_contains(v.pic_out_r, ev.x, ev.y): pic_zoom_step(&v.pic, -1)
			case rect_contains(v.pic_in_r, ev.x, ev.y):  pic_zoom_step(&v.pic, 1)
			case rect_contains(v.pic_pct_r, ev.x, ev.y): pic_zoom_to(&v.pic, 1, mid.x, mid.y)
			case:                                        _ = pic_event(&v.pic, ev)
			}
			return true
		}
		if d == nil || d.kind != .Text {
			if d != nil && d.kind == .Bytes && scroll_area_pointer_down(&v.scroll, v.text_r, ev.x, ev.y) do return true
			return true
		}
		if scroll_area_pointer_down(&v.scroll, v.text_r, ev.x, ev.y) do return true
		if d.reading {
			fr_press(app, ev)
			return true
		}
		if v.gutter_q_r.w > 0 && rect_contains(v.gutter_q_r, ev.x, ev.y) {
			fv_quote_begin(v.gutter_q_ln)
			return true
		}
		if !rect_contains(v.text_r, ev.x, ev.y) do return true
		if v.quote_open do fv_quote_cancel()
		v.focus = .Editor
		p := fv_pos_at(ev.x, ev.y)
		clicks := max(1, int(ev.key))
		shift := (ev.mods & MOD_SHIFT) != 0
		switch {
		case clicks >= 3:
			a, b := fv_line_bounds(d, p.line)
			d.anc, d.cur = a, b
			v.drag_mode = 2
			v.drag_anc_lo, v.drag_anc_hi = a, b
		case clicks == 2:
			a, b := fd_word_at(d, p)
			d.anc, d.cur = a, b
			v.drag_mode = 1
			v.drag_anc_lo, v.drag_anc_hi = a, b
		case shift:
			d.cur = p
			v.drag_mode = 0
		case:
			d.cur, d.anc = p, p
			v.drag_mode = 0
		}
		d.want_col = -1
		v.dragging = true
		return true

	case .Mouse_Move:
		if v.tree_scroll.dragging {
			_ = scroll_area_pointer_move(&v.tree_scroll, v.tree_r, ev.y)
			return true
		}
		if v.scroll.dragging {
			_ = scroll_area_pointer_move(&v.scroll, v.text_r, ev.y)
			return true
		}
		if v.pic.pressed && fv_pic_event(ev) do return true
		if fr_drag(ev.x, ev.y) do return true
		if v.dragging && !app.mouse_down do v.dragging = false
		if v.dragging && app.mouse_down && v.doc != nil && v.doc.kind == .Text {
			// Dragging past the edges scrolls.
			if ev.y < v.text_r.y do v.scroll.offset -= FV_LINE_H
			if ev.y > v.text_r.y + v.text_r.h do v.scroll.offset += FV_LINE_H
			scroll_area_clamp(&v.scroll, v.text_r.h)
			if v.mw > 0 {
				code_w := max(0, v.text_r.w - (v.code_x - v.text_r.x) - 10)
				max_h := max(0, f32(v.doc.max_len) * v.mw - code_w + v.mw * 4)
				if ev.x < v.code_x && v.hscroll > 0 do v.hscroll = max(0, v.hscroll - v.mw * 2)
				if ev.x > v.text_r.x + v.text_r.w - 10 do v.hscroll = min(max_h, v.hscroll + v.mw * 2)
			}
			fv_drag_extend(v.doc, ev.x, clamp(ev.y, v.text_r.y, v.text_r.y + v.text_r.h - 1))
			return true
		}
		return false

	case .Mouse_Up:
		was := v.dragging || v.scroll.dragging || v.tree_scroll.dragging || v.pic.pressed
		if v.pic.pressed do _ = fv_pic_event(ev)
		was |= fr_release()
		v.dragging = false
		scroll_area_pointer_up(&v.scroll)
		scroll_area_pointer_up(&v.tree_scroll)
		return was

	case .Key_Down, .Text, .IME_Marked:
		if !focused do return false
		ev := ev
		if ev.kind == .Key_Down && (ev.mods & MOD_CMD) != 0 && (ev.mods & (MOD_CTRL | MOD_ALT)) == 0 {
			return fv_cmd_key(app, ev)
		}
		if ev.kind == .Key_Down && (ev.mods & MOD_CMD) != 0 do return false
		switch v.focus {
		case .Filter:
			if ev.kind == .Key_Down {
				#partial switch ev.key {
				case .Escape:
					field_clear(&v.filter)
					v.focus = .Tree
					return true
				case .Up, .Down, .Enter, .Page_Up, .Page_Down:
					return fv_tree_key(app, ev)
				case .Tab:
					v.focus = v.doc != nil && v.doc.kind == .Text ? .Editor : .Tree
					return true
				}
			}
			if ev.kind == .Text || ev.kind == .Key_Down do field_history_sync(field_history_for(&v.filter, i64(v.focus)), app.elapsed_sec)
			_ = field_handle_event(&v.filter, ev)
			return true
		case .Find:
			if ev.kind == .Key_Down {
				#partial switch ev.key {
				case .Escape:
					fv_find_close()
					return true
				case .Enter:
					fv_find_go((ev.mods & MOD_SHIFT) != 0 ? -1 : 1)
					return true
				case .Tab:
					v.focus = .Editor
					return true
				}
			}
			if ev.kind == .Text || ev.kind == .Key_Down do field_history_sync(field_history_for(&v.find, i64(v.focus)), app.elapsed_sec)
			_ = field_handle_event(&v.find, ev)
			return true
		case .Quote:
			if ev.kind == .Key_Down {
				#partial switch ev.key {
				case .Escape:
					fv_quote_cancel()
					return true
				case .Enter:
					if v.quote_field.marked_len == 0 {
						fv_quote_commit(app)
						return true
					}
				}
			}
			if ev.kind == .Text || ev.kind == .Key_Down do field_history_sync(field_history_for(&v.quote_field, i64(v.focus)), app.elapsed_sec)
			_ = field_handle_event(&v.quote_field, ev)
			return true
		case .Tree:
			if ev.kind == .Key_Down {
				if fv_tree_key(app, ev) do return true
				if ev.key == .Escape && v.doc != nil && v.doc.kind == .Text {
					v.focus = .Editor
					return true
				}
				return true
			}
			// Typing in the tree starts a filter with that character (@pierre/trees).
			if ev.kind == .Text && ev.text_len > 0 && ev.text[0] > ' ' {
				field_clear(&v.filter)
				_ = field_handle_event(&v.filter, ev)
				v.focus = .Filter
			}
			return true
		case .Editor:
			d := v.doc
			if ev.kind == .Key_Down && d != nil && d.kind == .Image do _ = fv_pic_event(ev)
			if ev.kind == .Key_Down && fv_reading(d) do _ = fr_key(ev)
			if !fv_editing(d) do return true
			#partial switch ev.kind {
			case .Key_Down:
				_ = fv_editor_key(app, ev)
			case .IME_Marked:
				n := clamp(int(ev.text_len), 0, len(v.marked))
				copy(v.marked[:n], ev.text[:n])
				v.marked_len = n
			case .Text:
				v.marked_len = 0
				n := int(ev.text_len)
				if n <= 0 || d.read_only do return true
				t := string(ev.text[:n])
				printable := false
				for i in 0 ..< n do if t[i] >= 0x20 && t[i] != 0x7F do printable = true
				if !printable do return true
				fd_insert(d, t, .Type, f64(app.elapsed_sec))
				fv_ensure_visible()
			}
			return true
		}
	}
	return false
}

// The view's text inputs and code take an I-beam cursor.
fv_ibeam_at :: proc(x, y: f32) -> bool {
	v := &g_fv
	if rect_contains(v.filter_r, x, y) do return true
	if v.find_open && rect_contains(v.find_field_r, x, y) do return true
	if v.quote_open && rect_contains(v.quote_field_r, x, y) do return true
	d := v.doc
	if fv_reading(d) do return fr_text_at(x, y) && !fr_pointer_at(x, y)
	if d == nil || d.kind != .Text || !rect_contains(v.text_r, x, y) do return false
	if v.find_open && rect_contains(v.find_r, x, y) do return false
	if v.quote_open && rect_contains(v.quote_r, x, y) do return false
	return x >= v.code_x - 4
}

// Clears geometry so a hidden Files view takes no clicks.
fv_clear_geometry :: proc() {
	v := &g_fv
	v.side_r, v.filter_r, v.tree_r, v.body_r, v.text_r, v.path_r, v.save_r, v.open_r = {}, {}, {}, {}, {}, {}, {}, {}
	v.reload_r, v.notice_x_r, v.find_r, v.tb_find_r, v.tb_quote_r, v.gutter_q_r, v.quote_r = {}, {}, {}, {}, {}, {}, {}
	v.tb_read_r, v.pic_out_r, v.pic_in_r, v.pic_pct_r = {}, {}, {}, {}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_files_index_and_open :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("files")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src/deep/er", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/src/deep/er/x.odin", repo), transmute([]u8)string("package x\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", repo), transmute([]u8)string("one\nTWO\nthree\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", repo), transmute([]u8)string("ignored.log\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/ignored.log", repo), transmute([]u8)string("x\n"))

	x := files_index_load(fmt.tprintf("%s/src", repo), context.allocator)
	defer files_index_free(x)
	testing.expect(t, x.git, "git index")
	testing.expect(t, strings.has_suffix(x.root, strings.trim_prefix(repo, "/private")), "root is the repository top")
	st := make(map[string]u8, 8, context.temp_allocator)
	for p, i in x.paths do st[p] = x.status[i]
	_, has_ignored := st["ignored.log"]
	testing.expect(t, !has_ignored, "ignored files are not listed")
	testing.expect_value(t, st["a.txt"], u8('M'))
	testing.expect_value(t, st["src/deep/er/x.odin"], u8('A'))
	testing.expect_value(t, st["keep.txt"], u8(0))
	n := ftree_find(&x.tree, "src/deep/er/x.odin")
	testing.expect(t, n > 0 && x.changed[x.tree.nodes[n].parent], "changed folder")

	// Flattened row for the src/deep/er chain.
	rows := make([dynamic]Ftree_Row, context.temp_allocator)
	ftree_rows(&x.tree, &rows, proc(t: ^Ftree, node: i32, ud: rawptr) -> bool {return false}, nil)
	found := false
	for r in rows do if r.name == "src/deep/er" do found = true
	testing.expect(t, found, "src/deep/er is one row")
}

// The pointer is over an editable text surface in the Changes/Files pane (main.odin picks the I-beam).
diff_view_ibeam_at :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
	di := diff_agent_idx(app)
	if di < 0 || !is_agent_visible(app, di) do return false
	if g_dv.mode == .Files do return fv_ibeam_at(x, y)
	if g_df.open && rect_contains(g_df.field_r, x, y) do return true
	if changes_form_open(&g_dv) && rect_contains(g_dv.multi.bar.input,x,y) do return true
	if g_dga.mode != .None && rect_contains(g_dga.input_r, x, y) do return true
	if g_dv.editing && rect_contains(g_dv.edit_in_r, x, y) do return true
	return false
}

// The pointer is over something in the Files pane that opens or copies.
diff_view_pointer_at :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 || g_dv.mode != .Files do return false
	di := diff_agent_idx(app)
	if di < 0 || !is_agent_visible(app, di) do return false
	return fr_pointer_at(x, y)
}

fv_index_cwd :: proc() -> string {
	return g_fv.index_long != "" ? g_fv.index_long : string(g_fv.idx_cwd[:g_fv.idx_cwd_len])
}

fv_wanted :: proc() -> string {
	return g_fv.wanted_long != "" ? g_fv.wanted_long : string(g_fv.want_rel[:g_fv.want_rel_len])
}

fv_clear_wanted :: proc() {
	g_fv.want_rel_len = 0
	changes_own(&g_fv.wanted_long,"")
}

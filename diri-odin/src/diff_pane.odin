package diri

// Diff data + a read-only diff sheet (T3 Code: checkpointing/CheckpointDiffQuery.ts, Diffs.ts).
//
// Data: unified patch and numstat between two revisions, parsed into files -> hunks -> lines.
// Ranges:
//   Turn         pre/<N> (else turn/<N-1>) .. turn/<N> for the thread's latest checkpointed turn
//   Uncommitted  HEAD .. a snapshot tree of the work tree (includes untracked files)
//   Branch       merge-base(HEAD, base) .. the same snapshot tree
// All git runs happen on a background queue; the sheet only reads a prebuilt row table, so a
// frame does a binary search plus the visible rows (no scans, no allocation beyond temp text).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

ID_DIFF_SHEET :: Widget_Id(141)

DIFF_MAX_PATCH_BYTES :: 16 * 1024 * 1024

Diff_Line_Kind :: enum u8 {
	Context,
	Add,
	Del,
	No_Newline, // "\ No newline at end of file"
}

Diff_Line :: struct {
	text:   string, // without the leading ' ', '+', '-'
	old_no: i32,    // 0 when the line has no old side
	new_no: i32,
	kind:   Diff_Line_Kind,
}

Diff_Hunk :: struct {
	header:     string, // the full "@@ -a,b +c,d @@ ctx" line
	old_start:  i32,
	old_count:  i32,
	new_start:  i32,
	new_count:  i32,
	first_line: int,
	line_count: int,
}

Diff_File_Status :: enum u8 {
	Modified,
	Added,
	Deleted,
	Renamed,
}

Diff_File :: struct {
	old_path:   string,
	new_path:   string,
	status:     Diff_File_Status,
	binary:     bool,
	additions:  int,
	deletions:  int,
	first_hunk: int,
	hunk_count: int,
}

// Every string slices into `text`, which the patch owns.
Diff_Patch :: struct {
	text:      string,
	files:     [dynamic]Diff_File,
	hunks:     [dynamic]Diff_Hunk,
	lines:     [dynamic]Diff_Line,
	truncated: bool,
	allocator: runtime.Allocator,
}

diff_patch_destroy :: proc(p: ^Diff_Patch) {
	if p.allocator.procedure == nil {
		p^ = {}
		return
	}
	delete(p.text, p.allocator)
	delete(p.files)
	delete(p.hunks)
	delete(p.lines)
	p^ = {}
}

diff_file_display_path :: proc(f: ^Diff_File) -> string {
	return f.status == .Deleted ? f.old_path : f.new_path
}

// "a/x y" or "\"a/x\"" -> "x y". Git C-quotes unusual names; core.quotePath=false keeps UTF-8 raw.
@(private = "file")
diff_strip_path :: proc(raw: string, prefix: string) -> string {
	p := strings.trim_right(raw, "\t\r")
	if len(p) >= 2 && p[0] == '"' && p[len(p) - 1] == '"' do p = p[1:len(p) - 1]
	if p == "/dev/null" do return ""
	if strings.has_prefix(p, prefix) do return p[len(prefix):]
	return p
}

@(private = "file")
diff_parse_range :: proc(s: string) -> (start, count: i32) {
	// "12,5" or "12" (count 1)
	comma := strings.index_byte(s, ',')
	if comma < 0 {
		n, _ := strconv.parse_int(s)
		return i32(n), 1
	}
	a, _ := strconv.parse_int(s[:comma])
	b, _ := strconv.parse_int(s[comma + 1:])
	return i32(a), i32(b)
}

// Parses `git diff --patch` output. `text` is cloned into `allocator`; the result owns it.
diff_parse_patch :: proc(text: string, allocator := context.allocator) -> Diff_Patch {
	p := Diff_Patch{allocator = allocator}
	p.text = strings.clone(text, allocator)
	p.files = make([dynamic]Diff_File, 0, 16, allocator)
	p.hunks = make([dynamic]Diff_Hunk, 0, 32, allocator)
	p.lines = make([dynamic]Diff_Line, 0, 256, allocator)

	cur := -1
	hunk := -1
	old_left, new_left: i32
	old_no, new_no: i32
	rest := p.text
	for line in strings.split_lines_iterator(&rest) {
		// Inside a hunk the counts decide what a line is, so "--- x" content is never a header.
		if hunk >= 0 && (old_left > 0 || new_left > 0) {
			h := &p.hunks[hunk]
			f := &p.files[cur]
			kind := Diff_Line_Kind.Context
			body := line
			c := len(line) > 0 ? line[0] : ' '
			switch c {
			case '+':
				kind = .Add
				body = line[1:]
			case '-':
				kind = .Del
				body = line[1:]
			case '\\':
				kind = .No_Newline
			case:
				if len(line) > 0 do body = line[1:]
			}
			dl := Diff_Line{text = body, kind = kind}
			switch kind {
			case .Add:
				new_no += 1
				new_left -= 1
				dl.new_no = new_no
				f.additions += 1
			case .Del:
				old_no += 1
				old_left -= 1
				dl.old_no = old_no
				f.deletions += 1
			case .Context:
				old_no += 1
				new_no += 1
				old_left -= 1
				new_left -= 1
				dl.old_no = old_no
				dl.new_no = new_no
			case .No_Newline:
			}
			append(&p.lines, dl)
			h.line_count += 1
			continue
		}
		if hunk >= 0 && len(line) > 0 && line[0] == '\\' {
			// "\ No newline" right after the hunk's last counted line.
			append(&p.lines, Diff_Line{text = line, kind = .No_Newline})
			p.hunks[hunk].line_count += 1
			continue
		}

		if strings.has_prefix(line, "diff --git ") {
			append(&p.files, Diff_File{first_hunk = len(p.hunks)})
			cur = len(p.files) - 1
			hunk = -1
			// Fallback names from "diff --git a/X b/Y" (exact when the names have no " b/").
			hdr := line[len("diff --git "):]
			if sep := strings.index(hdr, " b/"); sep > 0 {
				p.files[cur].old_path = diff_strip_path(hdr[:sep], "a/")
				p.files[cur].new_path = diff_strip_path(hdr[sep + 1:], "b/")
			}
			continue
		}
		if cur < 0 do continue
		f := &p.files[cur]
		switch {
		case strings.has_prefix(line, "@@ "):
			// "@@ -a,b +c,d @@ section"
			end := strings.index(line[3:], " @@")
			if end < 0 do continue
			ranges := line[3:3 + end]
			sp := strings.index_byte(ranges, ' ')
			if sp < 0 || len(ranges) < 2 do continue
			os_, oc := diff_parse_range(strings.trim_prefix(ranges[:sp], "-"))
			ns, nc := diff_parse_range(strings.trim_prefix(ranges[sp + 1:], "+"))
			append(&p.hunks, Diff_Hunk{
				header = line, old_start = os_, old_count = oc, new_start = ns, new_count = nc,
				first_line = len(p.lines),
			})
			hunk = len(p.hunks) - 1
			f.hunk_count += 1
			old_left, new_left = oc, nc
			old_no, new_no = os_ - 1, ns - 1
			if oc == 0 do old_no = os_
			if nc == 0 do new_no = ns
		case strings.has_prefix(line, "--- "):
			f.old_path = diff_strip_path(line[4:], "a/")
			if len(f.old_path) == 0 do f.status = .Added
		case strings.has_prefix(line, "+++ "):
			f.new_path = diff_strip_path(line[4:], "b/")
			if len(f.new_path) == 0 do f.status = .Deleted
		case strings.has_prefix(line, "new file mode"):
			f.status = .Added
		case strings.has_prefix(line, "deleted file mode"):
			f.status = .Deleted
		case strings.has_prefix(line, "rename from "):
			f.status = .Renamed
			f.old_path = diff_strip_path(line[len("rename from "):], "")
		case strings.has_prefix(line, "rename to "):
			f.status = .Renamed
			f.new_path = diff_strip_path(line[len("rename to "):], "")
		case strings.has_prefix(line, "Binary files "), strings.has_prefix(line, "GIT binary patch"):
			f.binary = true
		}
	}
	for &f in p.files {
		if f.status == .Added && len(f.old_path) > 0 && len(f.new_path) == 0 do f.new_path = f.old_path
		if f.status == .Deleted && len(f.new_path) > 0 && len(f.old_path) == 0 do f.old_path = f.new_path
	}
	return p
}

Diff_Numstat_Entry :: struct {
	path:      string,
	old_path:  string, // set for renames
	additions: int,
	deletions: int,
	binary:    bool,
}

// Parses `git diff --numstat -z`: "A\tD\tpath\0" or, for renames, "A\tD\t\0old\0new\0".
// Strings slice into `text`.
diff_parse_numstat :: proc(text: string, allocator := context.temp_allocator) -> []Diff_Numstat_Entry {
	out := make([dynamic]Diff_Numstat_Entry, 0, 16, allocator)
	rest := text
	for len(rest) > 0 {
		nul := strings.index_byte(rest, 0)
		rec := nul >= 0 ? rest[:nul] : rest
		rest = nul >= 0 ? rest[nul + 1:] : ""
		if len(rec) == 0 do continue
		t1 := strings.index_byte(rec, '\t')
		if t1 < 0 do continue
		t2 := strings.index_byte(rec[t1 + 1:], '\t')
		if t2 < 0 do continue
		t2 += t1 + 1
		e: Diff_Numstat_Entry
		a, d := rec[:t1], rec[t1 + 1:t2]
		if a == "-" || d == "-" {
			e.binary = true
		} else {
			e.additions, _ = strconv.parse_int(a)
			e.deletions, _ = strconv.parse_int(d)
		}
		e.path = rec[t2 + 1:]
		if len(e.path) == 0 {
			// Rename: the next two NUL-terminated fields are old and new.
			n1 := strings.index_byte(rest, 0)
			if n1 < 0 do break
			e.old_path = rest[:n1]
			rest = rest[n1 + 1:]
			n2 := strings.index_byte(rest, 0)
			e.path = n2 >= 0 ? rest[:n2] : rest
			rest = n2 >= 0 ? rest[n2 + 1:] : ""
		}
		append(&out, e)
	}
	return out[:]
}

// ── git queries (background only) ────────────────────────────────────────────

Diff_Scope :: enum u8 {
	Turn,
	Uncommitted,
	Branch,
}

DIFF_GIT_DIFF_ARGS :: [?]string{
	"-c", "diff.relative=false", "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false",
	"-c", "diff.suppressBlankEmpty=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
	"--find-renames", "--submodule=short",
}

diff_git_patch :: proc(cwd, from, to: string) -> (string, bool) {
	args := make([dynamic]string, 0, 24, context.temp_allocator)
	base := DIFF_GIT_DIFF_ARGS
	append(&args, ..base[:])
	append(&args, "--patch", from, to)
	return cp_git(cwd, args[:])
}

diff_git_numstat :: proc(cwd, from, to: string) -> (string, bool) {
	args := make([dynamic]string, 0, 24, context.temp_allocator)
	base := DIFF_GIT_DIFF_ARGS
	append(&args, ..base[:])
	append(&args, "--numstat", "-z", from, to)
	return cp_git(cwd, args[:])
}

// Base branch for "Branch" scope: origin/HEAD, else origin/main|master, else main|master.
diff_resolve_base :: proc(cwd: string) -> (string, bool) {
	if sym, ok := cp_git(cwd, {"symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"}); ok && strings.has_prefix(sym, "refs/remotes/") {
		return sym[len("refs/remotes/"):], true
	}
	for cand in ([4]string{"origin/main", "origin/master", "main", "master"}) {
		if _, ok := cp_resolve_commit(cwd, cand); ok do return cand, true
	}
	return "", false
}

// Resolves the two revisions for a scope. `label` describes the range for the header.
diff_resolve_range :: proc(cwd, thread_id: string, scope: Diff_Scope) -> (from, to, label: string, err: string) {
	switch scope {
	case .Turn:
		n := checkpoint_latest_turn(cwd, thread_id)
		if n <= 0 do return "", "", "", "No turn checkpoints for this thread yet"
		to = checkpoint_turn_ref(thread_id, n)
		from = checkpoint_pre_ref(thread_id, n)
		if _, ok := cp_resolve_commit(cwd, from); !ok do from = checkpoint_turn_ref(thread_id, n - 1)
		if _, ok := cp_resolve_commit(cwd, from); !ok do return "", "", "", "This turn has no starting checkpoint"
		return from, to, fmt.tprintf("Turn %d", n), ""
	case .Uncommitted:
		if _, ok := cp_resolve_commit(cwd, "HEAD"); !ok do return "", "", "", "No commits yet"
		tree, ok := checkpoint_snapshot_tree(cwd)
		if !ok do return "", "", "", "Could not read the work tree"
		return "HEAD", tree, "Uncommitted, vs HEAD", ""
	case .Branch:
		base, bok := diff_resolve_base(cwd)
		if !bok do return "", "", "", "No base branch found"
		mb, mok := cp_git(cwd, {"merge-base", "HEAD", base})
		if !mok || len(mb) == 0 do return "", "", "", "No merge-base with the base branch"
		tree, ok := checkpoint_snapshot_tree(cwd)
		if !ok do return "", "", "", "Could not read the work tree"
		return mb, tree, fmt.tprintf("vs %s", base), ""
	}
	return "", "", "", "Unknown scope"
}

// ── Sheet state ──────────────────────────────────────────────────────────────

Diff_Row_Kind :: enum u8 {
	File,
	Hunk,
	Line,
	Note, // "Binary file", "No textual changes"
	Gap,
}

Diff_Row :: struct {
	kind: Diff_Row_Kind,
	idx:  i32, // file / hunk / line index
}

DIFF_FILE_H :: f32(32)
DIFF_HUNK_H :: f32(24)
DIFF_LINE_H :: f32(18)
DIFF_NOTE_H :: f32(26)
DIFF_GAP_H  :: f32(12)

Diff_Pane_State :: struct {
	scope:      Diff_Scope,
	cwd:        [1024]u8,
	cwd_len:    int,
	tid:        [160]u8,
	tid_len:    int,
	loading:    bool,
	gen:        int,
	label:      [160]u8,
	label_len:  int,
	err:        [160]u8,
	err_len:    int,
	patch:      Diff_Patch,
	rows:       [dynamic]Diff_Row,
	row_y:      [dynamic]f32, // len(rows)+1 prefix offsets
	file_row:   [dynamic]int,
	total_add:  int,
	total_del:  int,
	scroll:     Scroll_Area,
	list:       Scroll_Area,
	sel_file:   int,
	// Geometry from the last drawn frame (events arrive before this frame's draw).
	sheet_r:    Rect,
	close_r:    Rect,
	tab_r:      [3]Rect,
	list_r:     Rect,
	body_r:     Rect,
}

g_diff: Diff_Pane_State

@(private = "file") g_diff_bg_in_flight: bool
@(private = "file") g_diff_bg_pending:   bool
@(private = "file") g_diff_bg_gen:       int
@(private = "file") g_diff_bg_scope:     Diff_Scope
@(private = "file") g_diff_bg_cwd:       [1024]u8
@(private = "file") g_diff_bg_cwd_len:   int
@(private = "file") g_diff_bg_tid:       [160]u8
@(private = "file") g_diff_bg_tid_len:   int
@(private = "file") g_diff_bg_patch:     Diff_Patch
@(private = "file") g_diff_bg_label:     [160]u8
@(private = "file") g_diff_bg_label_len: int
@(private = "file") g_diff_bg_err:       [160]u8
@(private = "file") g_diff_bg_err_len:   int

diff_sheet_rect :: proc(width, height: f32) -> Rect {
	w := clamp(width - 80.0, 360.0, 1240.0)
	h := clamp(height - 72.0, 240.0, 1600.0)
	return Rect{(width - w) * 0.5, (height - h) * 0.5, w, h}
}

// Builds the flat row table and prefix offsets once per load.
diff_build_rows :: proc(s: ^Diff_Pane_State) {
	clear(&s.rows)
	clear(&s.row_y)
	clear(&s.file_row)
	s.total_add, s.total_del = 0, 0
	p := &s.patch
	for fi in 0 ..< len(p.files) {
		f := &p.files[fi]
		s.total_add += f.additions
		s.total_del += f.deletions
		append(&s.file_row, len(s.rows))
		append(&s.rows, Diff_Row{kind = .File, idx = i32(fi)})
		if f.binary || f.hunk_count == 0 {
			append(&s.rows, Diff_Row{kind = .Note, idx = i32(fi)})
		}
		for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
			h := &p.hunks[hi]
			append(&s.rows, Diff_Row{kind = .Hunk, idx = i32(hi)})
			for li in h.first_line ..< h.first_line + h.line_count {
				append(&s.rows, Diff_Row{kind = .Line, idx = i32(li)})
			}
		}
		append(&s.rows, Diff_Row{kind = .Gap})
	}
	y: f32 = 0
	reserve(&s.row_y, len(s.rows) + 1)
	for r in s.rows {
		append(&s.row_y, y)
		y += diff_row_h(r.kind)
	}
	append(&s.row_y, y)
	s.scroll.content_h = y
}

diff_row_h :: proc(k: Diff_Row_Kind) -> f32 {
	switch k {
	case .File: return DIFF_FILE_H
	case .Hunk: return DIFF_HUNK_H
	case .Line: return DIFF_LINE_H
	case .Note: return DIFF_NOTE_H
	case .Gap:  return DIFF_GAP_H
	}
	return DIFF_LINE_H
}

// First row whose bottom is below `y` (binary search over prefix offsets).
diff_first_visible_row :: proc(row_y: []f32, y: f32) -> int {
	n := len(row_y) - 1
	if n <= 0 do return 0
	lo, hi := 0, n - 1
	for lo < hi {
		mid := (lo + hi) / 2
		if row_y[mid + 1] <= y {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

diff_bg_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	cwd := string(g_diff_bg_cwd[:g_diff_bg_cwd_len])
	tid := string(g_diff_bg_tid[:g_diff_bg_tid_len])
	g_diff_bg_label_len, g_diff_bg_err_len = 0, 0
	from, to, label, err := diff_resolve_range(cwd, tid, g_diff_bg_scope)
	ws_set(g_diff_bg_label[:], &g_diff_bg_label_len, label)
	if len(err) > 0 {
		ws_set(g_diff_bg_err[:], &g_diff_bg_err_len, err)
		return
	}
	text, ok := diff_git_patch(cwd, from, to)
	if !ok {
		ws_set(g_diff_bg_err[:], &g_diff_bg_err_len, "git diff failed")
		return
	}
	truncated := false
	if len(text) > DIFF_MAX_PATCH_BYTES {
		cut := strings.last_index_byte(text[:DIFF_MAX_PATCH_BYTES], '\n')
		text = text[:max(0, cut)]
		truncated = true
	}
	g_diff_bg_patch = diff_parse_patch(text, runtime.heap_allocator())
	g_diff_bg_patch.truncated = truncated
}

diff_bg_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_diff_bg_in_flight = false
	if g_diff_bg_gen == g_diff.gen {
		diff_patch_destroy(&g_diff.patch)
		g_diff.patch = g_diff_bg_patch
		g_diff_bg_patch = {}
		g_diff.label, g_diff.label_len = g_diff_bg_label, g_diff_bg_label_len
		g_diff.err, g_diff.err_len = g_diff_bg_err, g_diff_bg_err_len
		g_diff.loading = false
		g_diff.scroll.offset = 0
		g_diff.list.offset = 0
		g_diff.sel_file = 0
		diff_build_rows(&g_diff)
	} else {
		diff_patch_destroy(&g_diff_bg_patch)
	}
	if g_diff_bg_pending {
		g_diff_bg_pending = false
		diff_pane_request()
	}
	diri_os_request_render()
}

diff_pane_request :: proc() {
	g_diff.gen += 1
	g_diff.loading = true
	if g_diff_bg_in_flight {
		g_diff_bg_pending = true
		return
	}
	g_diff_bg_gen = g_diff.gen
	g_diff_bg_scope = g_diff.scope
	g_diff_bg_cwd, g_diff_bg_cwd_len = g_diff.cwd, g_diff.cwd_len
	g_diff_bg_tid, g_diff_bg_tid_len = g_diff.tid, g_diff.tid_len
	g_diff_bg_patch = {}
	g_diff_bg_in_flight = true
	diri_os_dispatch_async_bg(diff_bg_work, diff_bg_done, nil)
}

// Opens the Changes sheet for the active thread's work tree.
diff_pane_open :: proc(app: ^App_State, cwd: string, width, height: f32, prefer_branch: bool) {
	clean := strings.trim_right(strings.trim_space(cwd), "/")
	if len(clean) == 0 do return
	tid := ""
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		tid = agent_id(&app.agents[app.active_agent])
	}
	same := string(g_diff.cwd[:g_diff.cwd_len]) == clean && string(g_diff.tid[:g_diff.tid_len]) == tid
	ws_set(g_diff.cwd[:], &g_diff.cwd_len, clean)
	ws_set(g_diff.tid[:], &g_diff.tid_len, tid)
	if !same do g_diff.scope = prefer_branch ? .Branch : .Uncommitted
	g_diff.sheet_r = diff_sheet_rect(width, height)
	if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_DIFF_SHEET, kind = .Modal, bounds = g_diff.sheet_r, trap_focus = true}) {
		trigger_overlay_entrance(app)
	}
	diff_pane_request()
}

diff_pane_handle_scroll :: proc(mx, my, dy: f32) {
	if rect_contains(g_diff.list_r, mx, my) {
		scroll_area_wheel(&g_diff.list, dy, g_diff.list_r.h)
	} else {
		scroll_area_wheel(&g_diff.scroll, dy, g_diff.body_r.h)
	}
}

diff_pane_handle_click :: proc(app: ^App_State, mx, my: f32) {
	if rect_contains(g_diff.close_r, mx, my) {
		behavior_dismiss_top(&app.beh)
		return
	}
	for r, i in g_diff.tab_r {
		if rect_contains(r, mx, my) {
			if Diff_Scope(i) != g_diff.scope {
				g_diff.scope = Diff_Scope(i)
				diff_pane_request()
			}
			return
		}
	}
	if rect_contains(g_diff.list_r, mx, my) {
		fi := int((my - g_diff.list_r.y + g_diff.list.offset) / DIFF_FILE_H)
		if fi >= 0 && fi < len(g_diff.file_row) {
			g_diff.sel_file = fi
			g_diff.scroll.offset = g_diff.row_y[g_diff.file_row[fi]]
			scroll_area_wheel(&g_diff.scroll, 0, g_diff.body_r.h) // clamp
		}
	}
}

@(private = "file")
diff_status_letter :: proc(f: ^Diff_File) -> string {
	switch f.status {
	case .Added:    return "A"
	case .Deleted:  return "D"
	case .Renamed:  return "R"
	case .Modified: return "M"
	}
	return "M"
}

// Tabs expanded to 4 columns, capped so draw_text's 256-glyph shaping buffer always holds it.
@(private = "file")
diff_line_visual :: proc(s: string, buf: []u8) -> string {
	n := 0
	for i in 0 ..< len(s) {
		if n >= len(buf) - 4 do break
		c := s[i]
		if c == '\t' {
			pad := 4 - (n % 4)
			for _ in 0 ..< pad {
				buf[n] = ' '
				n += 1
			}
		} else if c != '\r' {
			buf[n] = c
			n += 1
		}
	}
	for n > 0 && n < len(s) && (buf[n - 1] & 0xC0) == 0x80 do n -= 1 // never split a UTF-8 sequence
	if n > 0 && buf[n - 1] >= 0xC0 do n -= 1
	return string(buf[:n])
}

diff_pane_draw :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, width, height, mx, my, sc: f32, dt: f32) -> bool {
	s := &g_diff
	anim := false
	sr := diff_sheet_rect(width, height)
	s.sheet_r = sr
	behavior_set_overlay_bounds(&app.beh, ID_DIFF_SHEET, sr)

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	draw_surface(dl, rect_scale_center(sr, sc), 5, 16.0, th, 3)
	old := clip_push(dl, sr)
	defer dl.clip = old

	// Header: title, totals, scope tabs, close.
	hdr := Rect{sr.x, sr.y, sr.w, 48}
	draw_text_ellipsized(dl, "Changes", sr.x + 20, hdr, 90, 14.0, th.text, .Medium)
	tx := sr.x + 20 + measure_text("Changes", 14.0, .Medium) + 12
	if s.label_len > 0 {
		lbl := string(s.label[:s.label_len])
		draw_text_ellipsized(dl, lbl, tx, hdr, 200, 12.0, th.text_muted, .Regular)
		tx += min(200, measure_text(lbl, 12.0, .Regular)) + 12
	}
	if !s.loading && s.err_len == 0 && len(s.patch.files) > 0 {
		ab, db: [24]u8
		astr := fmt.bprintf(ab[:], "+%d", s.total_add)
		dstr := fmt.bprintf(db[:], "-%d", s.total_del)
		draw_text_ellipsized(dl, astr, tx, hdr, 80, 12.0, th.status_active, .Mono)
		tx += measure_text(astr, 12.0, .Mono) + 8
		draw_text_ellipsized(dl, dstr, tx, hdr, 80, 12.0, rgba_hex(0xEF4444), .Mono)
	}

	s.close_r = Rect{sr.x + sr.w - 40, sr.y + 10, 28, 28}
	if rect_contains(s.close_r, mx, my) do draw_rect(dl, s.close_r, th.hover_fill, 8.0)
	draw_close_icon(dl, s.close_r.x + 14, s.close_r.y + 14, th.text_muted)

	tabs := [3]string{"Last turn", "Uncommitted", "Branch"}
	rx := s.close_r.x - 8
	for i := 2; i >= 0; i -= 1 {
		w := measure_text(tabs[i], 12.0, .Regular) + 20
		rx -= w
		r := Rect{rx, sr.y + 11, w, 26}
		s.tab_r[i] = r
		sel := Diff_Scope(i) == s.scope
		if sel {
			draw_rect(dl, r, th.active_fill, 8.0)
		} else if rect_contains(r, mx, my) {
			draw_rect(dl, r, th.hover_fill, 8.0)
		}
		draw_text_center(dl, tabs[i], r, 12.0, sel ? th.text : th.text_secondary, .Regular)
		rx -= 4
	}
	draw_rect(dl, Rect{sr.x, sr.y + 48, sr.w, 1}, th.border)

	content := Rect{sr.x, sr.y + 49, sr.w, sr.h - 49}
	if s.loading && len(s.patch.files) == 0 {
		draw_text_center(dl, "Loading…", content, 12.5, th.text_muted)
		return anim
	}
	if s.err_len > 0 || len(s.patch.files) == 0 {
		msg := s.err_len > 0 ? string(s.err[:s.err_len]) : "No changes"
		draw_text_center(dl, msg, content, 12.5, th.text_muted)
		return anim
	}

	// File list.
	list_w := min(f32(280), sr.w * 0.32)
	s.list_r = Rect{content.x, content.y + 6, list_w, content.h - 12}
	s.list.content_h = f32(len(s.patch.files)) * DIFF_FILE_H
	draw_rect(dl, Rect{content.x + list_w, content.y, 1, content.h}, th.border)
	{
		lold := clip_push(dl, s.list_r)
		first := max(0, int(s.list.offset / DIFF_FILE_H))
		last := min(len(s.patch.files), first + int(s.list_r.h / DIFF_FILE_H) + 2)
		for fi in first ..< last {
			f := &s.patch.files[fi]
			r := Rect{s.list_r.x + 6, s.list_r.y + f32(fi) * DIFF_FILE_H - s.list.offset, list_w - 12, DIFF_FILE_H - 2}
			if fi == s.sel_file {
				draw_rect(dl, r, th.active_fill, 7.0)
			} else if rect_contains(r, mx, my) {
				draw_rect(dl, r, th.hover_fill, 7.0)
			}
			path := diff_file_display_path(f)
			name := path
			if sl := strings.last_index_byte(path, '/'); sl >= 0 do name = path[sl + 1:]
			ab, db: [24]u8
			astr := fmt.bprintf(ab[:], "+%d", f.additions)
			dstr := fmt.bprintf(db[:], "-%d", f.deletions)
			if f.binary do astr, dstr = "bin", ""
			dw := measure_text(dstr, 11.0, .Mono)
			aw := measure_text(astr, 11.0, .Mono)
			draw_text_right(dl, dstr, r, 8, 11.0, rgba_hex(0xEF4444), .Mono)
			draw_text_right(dl, astr, r, 8 + (dw > 0 ? dw + 6 : 0), 11.0, f.binary ? th.text_muted : th.status_active, .Mono)
			draw_text_ellipsized(dl, diff_status_letter(f), r.x + 8, r, 14, 11.0, th.text_muted, .Mono)
			draw_text_ellipsized(dl, name, r.x + 24, r, max(0, r.w - 24 - aw - dw - 26), 12.0, th.text, .Regular)
		}
		dl.clip = lold
	}

	// Body: unified hunks, culled to the visible rows.
	s.body_r = Rect{content.x + list_w + 1, content.y, content.w - list_w - 1, content.h}
	body := s.body_r
	scroll_area_wheel(&s.scroll, 0, body.h) // clamp after resize
	bold := clip_push(dl, body)
	mono_w := measure_text("0", 11.0, .Mono)
	gutter := mono_w * 5 + 10
	text_x := body.x + 10 + gutter * 2 + 26
	add_bg := th.status_active
	add_bg[3] = th.dark ? 0.14 : 0.12
	del_bg := rgba_hex(0xEF4444, th.dark ? 0.16 : 0.10)
	i := diff_first_visible_row(s.row_y[:], s.scroll.offset)
	bottom := s.scroll.offset + body.h
	vbuf: [240]u8
	for ; i < len(s.rows) && s.row_y[i] < bottom; i += 1 {
		row := s.rows[i]
		y := body.y + s.row_y[i] - s.scroll.offset
		rh := diff_row_h(row.kind)
		r := Rect{body.x, y, body.w, rh}
		switch row.kind {
		case .File:
			f := &s.patch.files[row.idx]
			draw_rect(dl, Rect{body.x, y, body.w, rh}, th.surfaces[2])
			draw_rect(dl, Rect{body.x, y + rh - 1, body.w, 1}, th.border)
			path := diff_file_display_path(f)
			if f.status == .Renamed do path = fmt.tprintf("%s → %s", f.old_path, f.new_path)
			draw_text_ellipsized(dl, path, body.x + 14, r, body.w - 120, 12.0, th.text, .Mono)
			ab, db: [24]u8
			dstr := fmt.bprintf(db[:], "-%d", f.deletions)
			draw_text_right(dl, dstr, r, 14, 11.0, rgba_hex(0xEF4444), .Mono)
			draw_text_right(dl, fmt.bprintf(ab[:], "+%d", f.additions), r, 20 + measure_text(dstr, 11.0, .Mono), 11.0, th.status_active, .Mono)
		case .Hunk:
			h := &s.patch.hunks[row.idx]
			draw_rect(dl, r, th.hover_fill)
			draw_text_ellipsized(dl, diff_line_visual(h.header, vbuf[:]), text_x - 14, r, body.w - (text_x - body.x), 11.0, th.text_muted, .Mono)
		case .Line:
			ln := &s.patch.lines[row.idx]
			sign := " "
			fg := th.text_secondary
			switch ln.kind {
			case .Add:
				draw_rect(dl, r, add_bg)
				sign = "+"
				fg = th.text
			case .Del:
				draw_rect(dl, r, del_bg)
				sign = "-"
				fg = th.text
			case .Context:
			case .No_Newline:
				fg = th.text_muted
			}
			nb: [16]u8
			if ln.old_no > 0 {
				ns := fmt.bprintf(nb[:], "%d", ln.old_no)
				draw_text_ellipsized(dl, ns, body.x + 10 + gutter - measure_text(ns, 11.0, .Mono), r, gutter, 11.0, th.text_muted, .Mono)
			}
			if ln.new_no > 0 {
				ns := fmt.bprintf(nb[:], "%d", ln.new_no)
				draw_text_ellipsized(dl, ns, body.x + 10 + gutter * 2 - measure_text(ns, 11.0, .Mono), r, gutter, 11.0, th.text_muted, .Mono)
			}
			if ln.kind != .No_Newline do draw_text_ellipsized(dl, sign, text_x - 14, r, 12, 12.0, th.text_muted, .Mono)
			txt := diff_line_visual(ln.text, vbuf[:])
			if len(txt) > 0 {
				old_c := clip_push(dl, Rect{text_x, y, body.x + body.w - text_x - 4, rh})
				draw_text(dl, txt, text_x, y + rh * 0.5 + 12.0 * 0.35, 12.0, fg, .Mono)
				dl.clip = old_c
			}
		case .Note:
			f := &s.patch.files[row.idx]
			draw_text_ellipsized(dl, f.binary ? "Binary file not shown" : "No textual changes", text_x - 14, r, body.w, 11.5, th.text_muted)
		case .Gap:
		}
	}
	dl.clip = bold
	if s.patch.truncated {
		draw_text_right(dl, "Patch truncated at 16 MB", Rect{body.x, body.y + body.h - 22, body.w, 20}, 24, 11.0, th.text_muted)
	}
	anim |= draw_overlay_scrollbar(dl, body, &s.scroll, mx, my, th, dt)
	return anim
}

// ── Tests ────────────────────────────────────────────────────────────────────

DIFF_TEST_PATCH :: `diff --git a/src/a.txt b/src/a.txt
index 1111111..2222222 100644
--- a/src/a.txt
+++ b/src/a.txt
@@ -1,3 +1,4 @@ fn main
 one
-two
+TWO
 three
+four
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
index 3333333..0000000
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-bye
\ No newline at end of file
diff --git a/new file.txt b/new file.txt
new file mode 100644
index 0000000..4444444
--- /dev/null
+++ b/new file.txt
@@ -0,0 +1,2 @@
+--- not a header
++++ also not
diff --git a/old.txt b/renamed.txt
similarity index 100%
rename from old.txt
rename to renamed.txt
diff --git a/img.png b/img.png
index 5555555..6666666 100644
Binary files a/img.png and b/img.png differ
`

@(test)
test_diff_parse_patch :: proc(t: ^testing.T) {
	p := diff_parse_patch(DIFF_TEST_PATCH)
	defer diff_patch_destroy(&p)
	testing.expect_value(t, len(p.files), 5)
	if len(p.files) != 5 do return

	a := &p.files[0]
	testing.expect_value(t, a.new_path, "src/a.txt")
	testing.expect_value(t, a.status, Diff_File_Status.Modified)
	testing.expect_value(t, a.additions, 2)
	testing.expect_value(t, a.deletions, 1)
	testing.expect_value(t, a.hunk_count, 1)
	h := p.hunks[a.first_hunk]
	testing.expect_value(t, h.old_start, 1)
	testing.expect_value(t, h.new_count, 4)
	testing.expect_value(t, h.line_count, 5)
	l := p.lines[h.first_line + 2] // "+TWO"
	testing.expect_value(t, l.kind, Diff_Line_Kind.Add)
	testing.expect_value(t, l.text, "TWO")
	testing.expect_value(t, l.new_no, 2)
	testing.expect_value(t, l.old_no, 0)
	last := p.lines[h.first_line + 4] // "+four" is new line 4
	testing.expect_value(t, last.new_no, 4)
	ctx := p.lines[h.first_line + 3] // " three": old 3, new 3
	testing.expect_value(t, ctx.old_no, 3)
	testing.expect_value(t, ctx.new_no, 3)

	g := &p.files[1]
	testing.expect_value(t, g.status, Diff_File_Status.Deleted)
	testing.expect_value(t, diff_file_display_path(g), "gone.txt")
	testing.expect_value(t, g.deletions, 1)
	gh := p.hunks[g.first_hunk]
	testing.expect_value(t, gh.line_count, 2) // "-bye" + "\ No newline"
	testing.expect_value(t, p.lines[gh.first_line + 1].kind, Diff_Line_Kind.No_Newline)

	n := &p.files[2]
	testing.expect_value(t, n.status, Diff_File_Status.Added)
	testing.expect_value(t, n.new_path, "new file.txt")
	testing.expect_value(t, n.additions, 2) // content lines that look like headers stay content
	testing.expect_value(t, p.lines[p.hunks[n.first_hunk].first_line].text, "--- not a header")

	r := &p.files[3]
	testing.expect_value(t, r.status, Diff_File_Status.Renamed)
	testing.expect_value(t, r.old_path, "old.txt")
	testing.expect_value(t, r.new_path, "renamed.txt")
	testing.expect_value(t, r.hunk_count, 0)

	testing.expect(t, p.files[4].binary, "binary detected")

	// Row table: binary-search culling finds the row under any offset.
	s: Diff_Pane_State
	s.patch = p
	diff_build_rows(&s)
	defer {
		delete(s.rows)
		delete(s.row_y)
		delete(s.file_row)
	}
	testing.expect_value(t, s.total_add, 4)
	testing.expect_value(t, s.total_del, 2)
	testing.expect_value(t, len(s.file_row), 5)
	testing.expect_value(t, diff_first_visible_row(s.row_y[:], 0), 0)
	testing.expect_value(t, diff_first_visible_row(s.row_y[:], DIFF_FILE_H + 1), 1)
	testing.expect_value(t, diff_first_visible_row(s.row_y[:], s.row_y[len(s.row_y) - 1] - 1), len(s.rows) - 1)

	ns := diff_parse_numstat("2\t1\tsrc/a.txt\x00-\t-\timg.png\x000\t0\t\x00old.txt\x00renamed.txt\x00")
	testing.expect_value(t, len(ns), 3)
	if len(ns) == 3 {
		testing.expect_value(t, ns[0].additions, 2)
		testing.expect_value(t, ns[0].path, "src/a.txt")
		testing.expect(t, ns[1].binary, "numstat binary")
		testing.expect_value(t, ns[2].old_path, "old.txt")
		testing.expect_value(t, ns[2].path, "renamed.txt")
	}
}

@(test)
test_diff_turn_range_against_checkpoints :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("diff")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	tid := "t-diff"
	_, ok0 := checkpoint_capture(repo, checkpoint_pre_ref(tid, 1), checkpoint_turn_ref(tid, 0))
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", repo), transmute([]u8)string("one\n2\nthree\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/untracked.txt", repo), transmute([]u8)string("u\n"))
	_, ok1 := checkpoint_capture(repo, checkpoint_turn_ref(tid, 1))
	testing.expect(t, ok0 && ok1, "captures")

	from, to, label, err := diff_resolve_range(repo, tid, .Turn)
	testing.expect_value(t, err, "")
	testing.expect_value(t, label, "Turn 1")
	text, ok := diff_git_patch(repo, from, to)
	testing.expect(t, ok, "patch")
	p := diff_parse_patch(text)
	defer diff_patch_destroy(&p)
	testing.expect_value(t, len(p.files), 2)
	num, nok := diff_git_numstat(repo, from, to)
	testing.expect(t, nok, "numstat")
	testing.expect_value(t, len(diff_parse_numstat(num)), 2)

	// Uncommitted includes the untracked file, via a snapshot tree; the real index is untouched.
	uf, ut, _, uerr := diff_resolve_range(repo, tid, .Uncommitted)
	testing.expect_value(t, uerr, "")
	utext, _ := diff_git_patch(repo, uf, ut)
	testing.expect(t, strings.contains(utext, "untracked.txt"), "uncommitted diff shows untracked files")
	st, _ := cp_git(repo, {"status", "--porcelain"})
	testing.expect(t, strings.contains(st, "?? untracked.txt"), "untracked file still untracked")
}

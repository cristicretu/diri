package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// ⌘P FOLDERS: a nested page of the ⌘K palette. Search the folders on this Mac and
// Enter starts a new session there, exactly like ⌘T, adding the folder as a project
// when it is not one yet.
//
// Source: a directory index under ~ built off the main thread (opendir/readdir with
// d_type, no stat, no symlinks), persisted to ~/.diri-odin/folder-index.tsv and
// refreshed lazily when the palette opens and the index is older than
// FOLDER_INDEX_MAX_AGE. Spotlight (mdfind) measured 0.45 to 1.0 s per query, too slow
// to follow keystrokes, so it is not used. Queries run on the main thread against the
// cached index only when the query changes (a 64-bit character mask rejects most
// entries before fuzzy scoring).
// ═════════════════════════════════════════════════════════════════════════════

FOLDER_MAX_DEPTH      :: 6       // levels below ~
FOLDER_REPO_DEPTH     :: 2       // levels indexed below a git repository root
FOLDER_MAX_ENTRIES    :: 120_000
FOLDER_INDEX_MAX_AGE  :: i64(20 * 60) // seconds
FOLDER_MAX_RECENTS    :: 24
FOLDER_MAX_RESULTS    :: 40
FOLDER_REPO_NONE      :: u8(255)

FOLDER_FLAG_GIT :: u8(1)

Folder_Entry :: struct {
	mask:       u64,
	off:        u32,
	len:        u16,
	name_off:   u16, // basename start within the path
	depth:      u8,  // below the walk root
	repo_depth: u8,  // below the nearest git root, FOLDER_REPO_NONE outside repos
	flags:      u8,
}

Folder_Index :: struct {
	root:       string,
	arena:      [dynamic]u8,
	entries:    [dynamic]Folder_Entry,
	built_unix: i64,
	walk_ms:    f64,
}

Folder_Tier :: enum u8 {
	Project,
	Recent,
	Git,
	Other,
}

Folder_Result :: struct {
	path_buf: [512]u8,
	path_len: int,
	name_off: int,
	tier:     Folder_Tier,
	flags:    u8,
	section:  Cmd_Section,
	hl:       [8][2]u16, // highlighted byte ranges in the name
	hl_n:     int,
}

Folder_Job :: enum u8 {
	None,
	Load,
	Walk,
}

Folder_Palette_State :: struct {
	cmd_r:         Rect,
	home:          string,
	index_path:    string,
	recents_path:  string,
	index:         Folder_Index,
	bg_index:      Folder_Index,
	bg_ok:         bool,
	job:           Folder_Job,
	load_tried:    bool,
	gen:           u64,
	recents:       [dynamic]string,
	recents_ready: bool,
	// Query cache: recomputed only when the query, index, projects or recents change.
	q_buf:         [256]u8,
	q_len:         int,
	cache_gen:     u64,
	cache_groups:  int,
	cache_valid:   bool,
	results:       [FOLDER_MAX_RESULTS]Folder_Result,
	result_count:  int,
	last_query_us: f64,
	matched:       [dynamic]u32, // entries matching q_buf, for narrowing as the query grows
	cands:         [dynamic]u32,
}

g_folders: Folder_Palette_State

// ── Paths ────────────────────────────────────────────────────────────────────

folder_palette_init_paths :: proc() {
	st := &g_folders
	if len(st.home) > 0 do return
	st.home = strings.clone(strings.trim_right(os.get_env("HOME", context.temp_allocator), "/"))
	dir := diri_ensure_data_dir()
	st.index_path = strings.clone(fmt.tprintf("%s/folder-index.tsv", dir))
	st.recents_path = strings.clone(fmt.tprintf("%s/folder-recents.txt", dir))
}

// "~/fun/dirijor" for display; paths outside home are shown whole.
folder_display_path :: proc(path, home: string, buf: []u8) -> string {
	if len(home) > 0 && strings.has_prefix(path, home) && (len(path) == len(home) || path[len(home)] == '/') {
		return fmt.bprintf(buf, "~%s", path[len(home):])
	}
	return path
}

folder_basename_off :: proc(path: string) -> int {
	i := strings.last_index_byte(path, '/')
	return i >= 0 && i + 1 < len(path) ? i + 1 : 0
}

// ── Walker ───────────────────────────────────────────────────────────────────

FOLDER_SKIP_NAMES :: [?]string{
	"Library", "Desktop", "Documents", "Downloads", "node_modules", "target", "build", "dist", "Caches", "__pycache__",
	"venv", "Pods", "DerivedData", "vendor", "bower_components", "site-packages",
}
FOLDER_SKIP_SUFFIXES :: [?]string{
	".app", ".bundle", ".framework", ".photoslibrary", ".musiclibrary", ".xcodeproj",
	".xcworkspace", ".xcassets", ".lproj", ".appex", ".plugin", ".kext", ".sparsebundle",
}
FOLDER_HIDDEN_ALLOWED :: [?]string{".config"}

folder_walk_skip :: proc(name: string) -> bool {
	if len(name) == 0 do return true
	if name[0] == '.' {
		for a in FOLDER_HIDDEN_ALLOWED do if name == a do return false
		return true
	}
	for s in FOLDER_SKIP_NAMES do if name == s do return true
	for s in FOLDER_SKIP_SUFFIXES do if strings.has_suffix(name, s) do return true
	return false
}

folder_char_bit :: #force_inline proc(c: u8) -> u64 {
	switch c {
	case 'a' ..= 'z': return 1 << u64(c - 'a')
	case 'A' ..= 'Z': return 1 << u64(c - 'A')
	case '0' ..= '9': return 1 << u64(26 + c - '0')
	case '-':         return 1 << 36
	case '_':         return 1 << 37
	case '.':         return 1 << 38
	case ' ':         return 0 // tokens are split on spaces
	case '/':         return 1 << 39
	}
	return 1 << 63
}

folder_mask :: proc(s: string) -> u64 {
	m: u64
	for i in 0 ..< len(s) do m |= folder_char_bit(s[i])
	return m
}

folder_index_path :: #force_inline proc(idx: ^Folder_Index, e: Folder_Entry) -> string {
	return string(idx.arena[e.off:][:e.len])
}

folder_index_add :: proc(idx: ^Folder_Index, path: string, depth, repo_depth, flags: u8) -> int {
	if len(path) == 0 || len(path) > 1023 do return -1
	off := len(idx.arena)
	append(&idx.arena, path)
	rel := path
	if len(idx.root) > 0 && strings.has_prefix(path, idx.root) do rel = path[len(idx.root):]
	append(&idx.entries, Folder_Entry{
		mask = folder_mask(rel), off = u32(off), len = u16(len(path)),
		name_off = u16(folder_basename_off(path)), depth = depth, repo_depth = repo_depth, flags = flags,
	})
	return len(idx.entries) - 1
}

folder_index_destroy :: proc(idx: ^Folder_Index) {
	delete(idx.arena)
	delete(idx.entries)
	delete(idx.root)
	idx^ = {}
}

// Breadth-first walk of `root`: shallow folders first, so the entry cap trims the deepest.
// Every listed folder is opened once to learn whether it holds `.git`.
folder_walk :: proc(root: string, idx: ^Folder_Index, max_depth := FOLDER_MAX_DEPTH, repo_depth_cap := FOLDER_REPO_DEPTH, max_entries := FOLDER_MAX_ENTRIES) {
	t0 := time.tick_now()
	clean_root := strings.trim_right(root, "/")
	idx.root = strings.clone(clean_root)
	path_c: [1100]u8
	kids := make([dynamic][2]int, 0, 64)      // (start, len) into names
	names := make([dynamic]u8, 0, 4096)
	defer delete(kids)
	defer delete(names)
	// Entry 0 is the root itself; it is never offered as a result.
	folder_index_add(idx, clean_root, 0, FOLDER_REPO_NONE, 0)
	for i := 0; i < len(idx.entries); i += 1 {
		e := idx.entries[i]
		p := folder_index_path(idx, e)
		if len(p) + 1 >= len(path_c) - 260 do continue
		copy(path_c[:], p)
		path_c[len(p)] = 0
		dir := posix.opendir(cstring(raw_data(path_c[:])))
		if dir == nil do continue
		clear(&kids)
		clear(&names)
		has_git := false
		for {
			de := posix.readdir(dir)
			if de == nil do break
			name := posix.dirent_name(de)
			nl := len(name)
			if name == "." || name == ".." do continue
			if name == ".git" {
				has_git = true
				continue
			}
			if de.d_type != .DIR do continue // symlinks and unknown types are not followed
			if folder_walk_skip(name) do continue
			append(&kids, [2]int{len(names), nl})
			append(&names, name)
		}
		posix.closedir(dir)
		rd := e.repo_depth
		if has_git {
			idx.entries[i].flags |= FOLDER_FLAG_GIT
			rd = 0
		}
		if int(e.depth) >= max_depth do continue
		child_rd := rd == FOLDER_REPO_NONE ? FOLDER_REPO_NONE : rd + 1
		if child_rd != FOLDER_REPO_NONE && int(child_rd) > repo_depth_cap do continue
		path_c[len(p)] = '/'
		for k in kids {
			if len(idx.entries) >= max_entries do break
			if len(p) + 1 + k[1] > len(path_c) do continue
			copy(path_c[len(p) + 1:], names[k[0]:][:k[1]])
			folder_index_add(idx, string(path_c[:len(p) + 1 + k[1]]), e.depth + 1, child_rd, 0)
		}
		if len(idx.entries) >= max_entries do break
	}
	idx.walk_ms = time.duration_milliseconds(time.tick_since(t0))
}

// ── Persistence ──────────────────────────────────────────────────────────────

folder_index_save :: proc(idx: ^Folder_Index, path: string) -> bool {
	sb := strings.builder_make(0, len(idx.arena) + len(idx.entries) * 8 + 64)
	defer strings.builder_destroy(&sb)
	fmt.sbprintf(&sb, "diri-folders\t1\t%d\t%s\n", idx.built_unix, idx.root)
	for e in idx.entries[1:] {
		fmt.sbprintf(&sb, "%d\t%d\t%d\t%s\n", e.flags, e.depth, e.repo_depth, folder_index_path(idx, e))
	}
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, sb.buf[:]) != nil do return false
	return os.rename(tmp, path) == nil
}

folder_index_load :: proc(idx: ^Folder_Index, path, want_root: string) -> bool {
	raw, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return false
	defer delete(raw)
	text := string(raw)
	header, ok := strings.split_lines_iterator(&text)
	if !ok do return false
	hp := strings.split(header, "\t", context.temp_allocator)
	if len(hp) < 4 || hp[0] != "diri-folders" || hp[1] != "1" || hp[3] != want_root do return false
	idx.root = strings.clone(want_root)
	idx.built_unix = i64(strconv.parse_i64(hp[2]) or_else 0)
	reserve(&idx.arena, len(raw))
	folder_index_add(idx, want_root, 0, FOLDER_REPO_NONE, 0)
	for line in strings.split_lines_iterator(&text) {
		f := line
		a := strings.index_byte(f, '\t'); if a < 0 do continue
		flags := u8(strconv.parse_uint(f[:a]) or_else 0); f = f[a + 1:]
		b := strings.index_byte(f, '\t'); if b < 0 do continue
		depth := u8(strconv.parse_uint(f[:b]) or_else 0); f = f[b + 1:]
		c := strings.index_byte(f, '\t'); if c < 0 do continue
		rd := u8(strconv.parse_uint(f[:c]) or_else 255); f = f[c + 1:]
		if !strings.has_prefix(f, want_root) do continue
		folder_index_add(idx, f, depth, rd, flags)
	}
	return len(idx.entries) > 1
}

folder_recents_load :: proc(st: ^Folder_Palette_State) {
	for r in st.recents do delete(r)
	clear(&st.recents)
	raw, err := os.read_entire_file_from_path(st.recents_path, context.temp_allocator)
	if err != nil do return
	text := string(raw)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if len(l) == 0 || !path_abs(l) do continue
		if len(st.recents) >= FOLDER_MAX_RECENTS do break
		dup := false
		for r in st.recents do if r == l { dup = true; break }
		if !dup do append(&st.recents, strings.clone(l))
	}
}

folder_recents_save :: proc(st: ^Folder_Palette_State) -> bool {
	if len(st.recents_path) == 0 do return false
	sb := strings.builder_make(context.temp_allocator)
	for r in st.recents do fmt.sbprintf(&sb, "%s\n", r)
	tmp := fmt.tprintf("%s.tmp", st.recents_path)
	if os.write_entire_file(tmp, sb.buf[:]) != nil do return false
	return os.rename(tmp, st.recents_path) == nil
}

// Most recent first, deduplicated, capped.
folder_recents_push :: proc(st: ^Folder_Palette_State, path: string) {
	clean := strings.trim_right(path, "/")
	if len(clean) == 0 do return
	for r, i in st.recents {
		if r == clean {
			s := st.recents[i]
			ordered_remove(&st.recents, i)
			inject_at(&st.recents, 0, s)
			st.cache_valid = false
			return
		}
	}
	inject_at(&st.recents, 0, strings.clone(clean))
	for len(st.recents) > FOLDER_MAX_RECENTS {
		delete(pop(&st.recents))
	}
	st.cache_valid = false
}

// ── Background refresh ───────────────────────────────────────────────────────

folder_bg_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	st := &g_folders
	st.bg_index = {}
	st.bg_ok = false
	switch st.job {
	case .None:
	case .Load:
		st.bg_ok = folder_index_load(&st.bg_index, st.index_path, st.home)
	case .Walk:
		folder_walk(st.home, &st.bg_index)
		st.bg_index.built_unix = diri_now_unix()
		st.bg_ok = len(st.bg_index.entries) > 1
		if st.bg_ok do _ = folder_index_save(&st.bg_index, st.index_path)
	}
	if !st.bg_ok do folder_index_destroy(&st.bg_index)
}

folder_bg_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	st := &g_folders
	finished := st.job
	st.job = .None
	if st.bg_ok {
		folder_index_destroy(&st.index)
		st.index = st.bg_index
		st.bg_index = {}
		st.gen += 1
		st.cache_valid = false
	}
	if finished == .Load do folder_refresh_if_stale()
	diri_os_request_render()
}

folder_start_job :: proc(job: Folder_Job) {
	if g_folders.job != .None do return
	g_folders.job = job
	diri_os_dispatch_async_bg(folder_bg_work, folder_bg_done, nil)
}

folder_refresh_if_stale :: proc() {
	st := &g_folders
	if st.job != .None do return
	if !st.load_tried {
		st.load_tried = true
		folder_start_job(.Load)
		return
	}
	if len(st.index.entries) <= 1 || diri_now_unix() - st.index.built_unix > FOLDER_INDEX_MAX_AGE {
		folder_start_job(.Walk)
	}
}

folder_indexing :: proc() -> bool {
	return g_folders.job != .None && len(g_folders.index.entries) <= 1
}

// ── Fuzzy matching ───────────────────────────────────────────────────────────

folder_lower :: #force_inline proc(c: u8) -> u8 {
	return c >= 'A' && c <= 'Z' ? c + 32 : c
}

folder_is_boundary :: #force_inline proc(s: string, i: int) -> bool {
	if i == 0 do return true
	p := s[i - 1]
	if p == '/' || p == '-' || p == '_' || p == '.' || p == ':' || p == ' ' do return true
	return s[i] >= 'A' && s[i] <= 'Z' && p >= 'a' && p <= 'z'
}

Folder_Hl :: struct {
	r: [8][2]u16,
	n: int,
}

folder_hl_add :: proc(hl: ^Folder_Hl, s, e: int) {
	if hl == nil do return
	if hl.n > 0 && int(hl.r[hl.n - 1][1]) == s {
		hl.r[hl.n - 1][1] = u16(e)
		return
	}
	if hl.n < len(hl.r) {
		hl.r[hl.n] = {u16(s), u16(e)}
		hl.n += 1
	}
}

// Case-insensitive: a contiguous substring scores highest (more at the start or a word
// boundary, most for an exact match); otherwise an in-order subsequence with bonuses for
// word starts and runs. Shorter targets win ties.
folder_fuzzy :: proc(q, s: string, hl: ^Folder_Hl = nil, scatter := true) -> (score: int, ok: bool) {
	if len(q) == 0 do return 0, true
	if len(q) > len(s) do return 0, false
	best := -1
	best_b := false
	for i := 0; i + len(q) <= len(s); i += 1 {
		if folder_lower(s[i]) != folder_lower(q[0]) do continue
		m := true
		for j in 1 ..< len(q) {
			if folder_lower(s[i + j]) != folder_lower(q[j]) { m = false; break }
		}
		if !m do continue
		b := folder_is_boundary(s, i)
		if best < 0 || (b && !best_b) {
			best, best_b = i, b
			if b do break
		}
	}
	if best >= 0 {
		score = 100 + len(q) * 4
		if best == 0 do score += 60
		else if best_b do score += 35
		if len(q) == len(s) do score += 80
		score -= min(len(s) - len(q), 40)
		folder_hl_add(hl, best, best + len(q))
		return score, true
	}
	if !scatter do return 0, false
	qi := 0
	prev := -2
	for si in 0 ..< len(s) {
		if qi >= len(q) do break
		if folder_lower(s[si]) != folder_lower(q[qi]) do continue
		bonus := 4
		if folder_is_boundary(s, si) do bonus += 10
		if prev == si - 1 do bonus += 8
		score += bonus
		folder_hl_add(hl, si, si + 1)
		prev = si
		qi += 1
	}
	if qi < len(q) {
		if hl != nil do hl.n = 0
		return 0, false
	}
	score -= min((len(s) - len(q)) / 2, 30)
	return max(score, 1), true
}

FOLDER_TIER_BONUS := [Folder_Tier]int{.Project = 300, .Recent = 250, .Git = 120, .Other = 0}

// Scores one folder against the space-separated query tokens: each token must match the
// folder name (fuzzy, worth double, highlighted) or appear verbatim in its home-relative
// path (scattered letters across a whole path match almost anything).
folder_score :: proc(tokens: []string, path, rel: string, name_off: int, tier: Folder_Tier, depth: int, hl: ^Folder_Hl) -> (int, bool) {
	name := path[name_off:]
	total := 0
	hl.n = 0
	for tok in tokens {
		has_slash := strings.index_byte(tok, '/') >= 0
		if !has_slash {
			tmp: Folder_Hl
			if s, ok := folder_fuzzy(tok, name, &tmp); ok {
				total += s * 2
				for k in 0 ..< tmp.n do folder_hl_add_sorted(hl, tmp.r[k])
				continue
			}
		}
		s, ok := folder_fuzzy(tok, rel, nil, false)
		if !ok do return 0, false
		total += s
	}
	return total + FOLDER_TIER_BONUS[tier] - depth * 10 - len(rel) / 2, true
}

folder_hl_add_sorted :: proc(hl: ^Folder_Hl, r: [2]u16) {
	if hl.n >= len(hl.r) do return
	i := hl.n
	for i > 0 && hl.r[i - 1][0] > r[0] {
		hl.r[i] = hl.r[i - 1]
		i -= 1
	}
	hl.r[i] = r
	hl.n += 1
}

folder_depth_of :: proc(rel: string) -> int {
	return max(0, strings.count(rel, "/") - 1)
}

// ── Query ────────────────────────────────────────────────────────────────────

Folder_Pinned :: struct {
	path:  string,
	tier:  Folder_Tier,
	flags: u8,
}

Folder_Top :: struct {
	path:     string,
	name_off: int,
	tier:     Folder_Tier,
	flags:    u8,
	rank:     int,
	hl:       Folder_Hl,
}

folder_top_insert :: proc(top: ^[FOLDER_MAX_RESULTS]Folder_Top, n: ^int, cand: Folder_Top) {
	if n^ == len(top) && cand.rank <= top[n^ - 1].rank do return
	i := n^ < len(top) ? n^ : len(top) - 1
	if n^ < len(top) do n^ += 1
	for i > 0 && top[i - 1].rank < cand.rank {
		top[i] = top[i - 1]
		i -= 1
	}
	top[i] = cand
}

folder_result_set :: proc(r: ^Folder_Result, path: string, tier: Folder_Tier, flags: u8, sec: Cmd_Section, hl: ^Folder_Hl) {
	r^ = {}
	n := min(len(path), len(r.path_buf))
	copy(r.path_buf[:n], path[:n])
	r.path_len = n
	r.name_off = folder_basename_off(string(r.path_buf[:n]))
	r.tier = tier
	r.flags = flags
	r.section = sec
	if hl != nil {
		r.hl_n = hl.n
		for k in 0 ..< hl.n do r.hl[k] = hl.r[k]
	}
}

folder_result_path :: proc(r: ^Folder_Result) -> string {
	return string(r.path_buf[:r.path_len])
}

folder_result_name :: proc(r: ^Folder_Result) -> string {
	p := folder_result_path(r)
	return p[r.name_off:]
}

folder_index_flags_for :: proc(idx: ^Folder_Index, path: string) -> u8 {
	// Only used for the handful of pinned rows, on query change: a linear scan of the
	// shallow part of the index is cheaper than keeping a 100k-key map.
	if !strings.has_prefix(path, idx.root) do return 0
	want_depth := folder_depth_of(path[len(idx.root):]) + 1
	for e in idx.entries {
		if int(e.depth) != want_depth || int(e.len) != len(path) do continue
		if folder_index_path(idx, e) == path do return e.flags
	}
	return 0
}

// Fills `out` with ranked folders. Empty query: projects, then recent folders.
// `cands` (entry indices) narrows the scan when the query extends the previous one;
// `matched` collects every matching entry index for the next keystroke.
folder_search :: proc(idx: ^Folder_Index, pinned: []Folder_Pinned, home, query: string, out: []Folder_Result, cands: []u32 = nil, use_cands := false, matched: ^[dynamic]u32 = nil) -> int {
	q := strings.trim_space(query)
	n := 0
	if len(q) == 0 {
		for p in pinned {
			if n >= len(out) do break
			sec := p.tier == .Project ? Cmd_Section.Folder_Projects : Cmd_Section.Folder_Recent
			folder_result_set(&out[n], p.path, p.tier, p.flags, sec, nil)
			n += 1
		}
		return n
	}
	tok_buf: [8]string
	tok_n := 0
	qm: u64
	rest := q
	for tok in strings.split_iterator(&rest, " ") {
		if len(tok) == 0 || tok_n >= len(tok_buf) do continue
		tok_buf[tok_n] = tok
		tok_n += 1
		qm |= folder_mask(tok)
	}
	tokens := tok_buf[:tok_n]
	top: [FOLDER_MAX_RESULTS]Folder_Top
	tn := 0
	rel_buf: [1100]u8
	for p in pinned {
		rel := folder_display_path(p.path, home, rel_buf[:])
		c := Folder_Top{path = p.path, name_off = folder_basename_off(p.path), tier = p.tier, flags = p.flags}
		if s, ok := folder_score(tokens, p.path, rel, c.name_off, p.tier, folder_depth_of(rel), &c.hl); ok {
			c.rank = s
			folder_top_insert(&top, &tn, c)
		}
	}
	if matched != nil do clear(matched)
	if idx != nil && len(idx.entries) > 1 {
		root_len := len(idx.root)
		total := use_cands ? len(cands) : len(idx.entries) - 1
		for ci in 0 ..< total {
			ei := use_cands ? int(cands[ci]) : ci + 1
			if ei <= 0 || ei >= len(idx.entries) do continue
			e := idx.entries[ei]
			if e.mask & qm != qm do continue
			path := folder_index_path(idx, e)
			// Match against "~/rel" semantics without formatting: rel starts at the root's "/".
			rel := path[root_len:]
			tier := (e.flags & FOLDER_FLAG_GIT) != 0 ? Folder_Tier.Git : Folder_Tier.Other
			c := Folder_Top{path = path, name_off = int(e.name_off), tier = tier, flags = e.flags}
			s, ok := folder_score(tokens, path, rel, c.name_off, tier, int(e.depth) - 1, &c.hl)
			if !ok do continue
			if matched != nil do append(matched, u32(ei))
			c.rank = s
			if tn == len(top) && c.rank <= top[tn - 1].rank do continue
			dup := false
			for p in pinned do if p.path == path { dup = true; break }
			if dup do continue
			folder_top_insert(&top, &tn, c)
		}
	}
	for i in 0 ..< tn {
		if n >= len(out) do break
		folder_result_set(&out[n], top[i].path, top[i].tier, top[i].flags, .Folder_Results, &top[i].hl)
		n += 1
	}
	return n
}

// ── Palette integration (called from main.odin) ──────────────────────────────

folder_palette_active :: proc(app: ^App_State) -> bool {
	return cmd_page(&app.beh) == .Folders
}

folder_palette_ensure_ready :: proc() {
	folder_palette_init_paths()
	if !g_folders.recents_ready {
		g_folders.recents_ready = true
		folder_recents_load(&g_folders)
	}
	folder_refresh_if_stale()
}

// Switches an open palette to the folders page, or opens the palette on it.
folder_palette_enter :: proc(app: ^App_State, animate: bool) {
	folder_palette_ensure_ready()
	g_folders.cache_valid = false
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	app.beh.focus_visible = true
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	if behavior_is_open(&app.beh, ID_CMD_MENU) {
		app.beh.focused_id = ID_CMD_INPUT
		cmd_page_set(&app.beh, .Folders)
		return
	}
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_CMD_MENU, kind = .Modal,
		bounds = g_folders.cmd_r, trigger_id = ID_CMD_TRIG,
		initial_focus_id = ID_CMD_INPUT,
		roving_count = 1, roving_index = 0, cmd_page = .Folders,
	}) && animate {
		trigger_overlay_entrance(app)
	}
}

// ⌘P: open on the folders page; a second ⌘P closes it.
folder_palette_toggle :: proc(app: ^App_State) {
	if folder_palette_active(app) {
		for app.beh.overlay_count > 0 {
			id, _ := behavior_dismiss_top(&app.beh)
			if id == ID_CMD_MENU do break
		}
		return
	}
	for app.beh.overlay_count > 0 {
		if top, ok := behavior_top_overlay(&app.beh); ok && top.id == ID_CMD_MENU do break
		behavior_dismiss_top(&app.beh)
	}
	folder_palette_enter(app, !behavior_is_open(&app.beh, ID_CMD_MENU))
}

folder_palette_leave :: proc(app: ^App_State) {
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	cmd_page_set(&app.beh, .Root)
}

// Esc, or Backspace on an empty query, returns to the root ⌘K list. True when consumed.
folder_palette_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !folder_palette_active(app) do return false
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_CMD_MENU do return false
	if ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL | MOD_SHIFT) != 0 do return false
	if ev.key == .Escape || (ev.key == .Backspace && app.cmd_field.len == 0 && app.cmd_field.marked_len == 0) {
		folder_palette_leave(app)
		return true
	}
	return false
}

folder_collect_pinned :: proc(app: ^App_State, out: []Folder_Pinned) -> int {
	n := 0
	for gi in 0 ..< app.group_count {
		g := &app.groups[gi]
		if g.path_len <= 0 || n >= len(out) do continue
		p := strings.trim_right(string(g.path_buf[:g.path_len]), "/")
		if len(p) == 0 || !path_abs(p) do continue
		dup := false
		for k in 0 ..< n do if out[k].path == p { dup = true; break }
		if dup do continue
		out[n] = Folder_Pinned{path = p, tier = .Project}
		n += 1
	}
	for r in g_folders.recents {
		if n >= len(out) do break
		dup := false
		for k in 0 ..< n do if out[k].path == r { dup = true; break }
		if dup do continue
		out[n] = Folder_Pinned{path = r, tier = .Recent}
		n += 1
	}
	for k in 0 ..< n do out[k].flags = folder_index_flags_for(&g_folders.index, out[k].path)
	return n
}

// Palette rows for the folders page. Recomputed only when something it depends on changed.
folder_palette_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry) -> int {
	st := &g_folders
	ql := min(len(query), len(st.q_buf))
	same := st.cache_valid && st.cache_gen == st.gen && st.cache_groups == app.group_count &&
		st.q_len == ql && string(st.q_buf[:ql]) == query[:ql]
	if !same {
		t0 := time.tick_now()
		pinned: [MAX_GROUPS + FOLDER_MAX_RECENTS]Folder_Pinned
		pn := folder_collect_pinned(app, pinned[:])
		// Typing more only narrows: rescan just the previous matches.
		prev := string(st.q_buf[:st.q_len])
		narrow := st.cache_valid && st.cache_gen == st.gen && len(strings.trim_space(prev)) > 0 &&
			len(query) > len(prev) && strings.has_prefix(query, prev)
		if narrow {
			clear(&st.cands)
			append(&st.cands, ..st.matched[:])
		}
		st.result_count = folder_search(&st.index, pinned[:pn], st.home, query, st.results[:], st.cands[:], narrow, &st.matched)
		copy(st.q_buf[:ql], query[:ql])
		st.q_len = ql
		st.cache_gen = st.gen
		st.cache_groups = app.group_count
		st.cache_valid = true
		st.last_query_us = time.duration_microseconds(time.tick_since(t0))
	}
	n := 0
	for i in 0 ..< st.result_count {
		if n >= len(out) do break
		out[n] = Cmd_Entry{kind = .Folder_Path, agent_idx = -1, label = folder_result_name(&st.results[i]), search_idx = i}
		n += 1
	}
	cmd_layout_build(out[:n])
	return n
}

// Enter on a folder: the ⌘T action in that folder. An existing project is reused,
// any other folder becomes a project first. Returns the project index, or -1.
folder_palette_open_path :: proc(app: ^App_State, path: string) -> int {
	clean := strings.trim_right(path, "/")
	if len(clean) == 0 do return -1
	gidx := add_or_select_project_folder(app, clean)
	if gidx < 0 do return -1
	start_new_chat_home(app, gidx)
	folder_recents_push(&g_folders, clean)
	_ = folder_recents_save(&g_folders)
	return gidx
}

folder_palette_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	i := entry.search_idx
	if i < 0 || i >= g_folders.result_count do return
	path := strings.clone(folder_result_path(&g_folders.results[i]), context.temp_allocator)
	if !os.is_dir(path) {
		// The index is stale (folder moved or deleted): rebuild it next time.
		g_folders.index.built_unix = 0
		return
	}
	_ = folder_palette_open_path(app, path)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

FOLDER_CHIP_GAP :: f32(8.0)

folder_chip_width :: proc(loc: Locale) -> f32 {
	return measure_text(tr(loc, .Folder_Chip), 11.5, .Medium) + 18
}

// Called every frame with the palette rect: remembers it and makes room for the scope chip.
folder_palette_layout_input :: proc(app: ^App_State, cmd_r: Rect, input_r: ^Rect) {
	g_folders.cmd_r = cmd_r
	if !folder_palette_active(app) do return
	cw := folder_chip_width(app.locale) + FOLDER_CHIP_GAP
	input_r.x += cw
	input_r.w = max(40, input_r.w - cw)
}

folder_palette_draw_chip :: proc(app: ^App_State, dl: ^Draw_List, cmd_r: Rect, th: ^Theme) {
	if !folder_palette_active(app) do return
	cw := folder_chip_width(app.locale)
	is_aero := theme_skin(th).input_style == .Aero_Box
	r := is_aero ? Rect{cmd_r.x + 36, cmd_r.y + 15, cw, 20} : Rect{cmd_r.x + 38, cmd_r.y + 15, cw, 22}
	if is_aero {
		draw_rect(dl, r, rgba_hex(0xDCEBFC), 2.0, rgba_hex(0x7DA2CE), 1.0)
		draw_text_center(dl, tr(app.locale, .Folder_Chip), r, 11.0, rgba_hex(0x1E395B), .Medium)
	} else {
		draw_rect(dl, r, th.hover_fill, 11.0, th.border, 1.0)
		draw_text_center(dl, tr(app.locale, .Folder_Chip), r, 11.5, th.text_secondary, .Medium)
	}
}

folder_palette_placeholder :: proc(app: ^App_State) -> string {
	return folder_palette_active(app) ? tr(app.locale, .Folder_Placeholder) : tr(app.locale, .Search_Placeholder)
}

folder_palette_empty_text :: proc(app: ^App_State) -> string {
	if folder_palette_active(app) && folder_indexing() do return tr(app.locale, .Folder_Indexing)
	return tr(app.locale, .No_Matches)
}

// Folder row: branch icon for git repositories, folder icon otherwise; the name (query
// matches in the strong color) and the home-relative path muted after it.
draw_folder_cmd_row :: proc(dl: ^Draw_List, e: Cmd_Entry, ir: Rect, sel: bool, th: ^Theme) {
	i := e.search_idx
	if i < 0 || i >= g_folders.result_count do return
	r := &g_folders.results[i]
	icon_c := skin_selection_fg(th, sel, sel ? th.text : th.text_muted)
	if !draw_project_icon(dl, folder_result_path(r), ir.x + 16, ir.y + 16, 14, th, 1, false) { // known project icon (project_icons.odin)
		draw_ui_icon(dl, (r.flags & FOLDER_FLAG_GIT) != 0 ? .Git_Branch_02 : .Folder, ir.x + 16, ir.y + 16, 13.0, icon_c)
	}
	name := folder_result_name(r)
	label_x := ir.x + 32
	avail := max(0, ir.w - (label_x - ir.x) - 12)
	name_w := min(measure_text(name, 13.0, .Regular), avail * 0.6)
	name_fg := skin_selection_fg(th, sel, sel ? th.text : th.text_secondary)
	hi_fg := skin_selection_fg(th, sel, th.text)
	if r.hl_n > 0 {
		draw_highlighted_line(dl, name, r.hl[:r.hl_n], label_x, ir, name_w, 13.0, name_fg, hi_fg)
	} else {
		draw_text_ellipsized(dl, name, label_x, ir, name_w, 13.0, name_fg, .Regular)
	}
	buf: [600]u8
	disp := folder_display_path(folder_result_path(r), g_folders.home, buf[:])
	px := label_x + name_w + 10
	pw := max(0, ir.x + ir.w - 12 - px)
	draw_text_ellipsized(dl, disp, px, ir, pw, 11.5, skin_selection_fg(th, sel, th.text_muted), .Regular)
}

folder_entry_section :: proc(e: Cmd_Entry) -> Cmd_Section {
	if e.search_idx < 0 || e.search_idx >= g_folders.result_count do return .Folder_Results
	return g_folders.results[e.search_idx].section
}

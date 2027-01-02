package diri

// Links to files in chats and terminals: `src/app.ts:42`, `Foo.m:23:5`, `README.md`,
// `/abs/path.c:7`, `~/x.md`, `src/app.ts#L42`, file:// URLs and Markdown links to relative paths.
// On Windows also `C:\x\app.ts:42:7` and `C:/x/app.ts`, the way agents there print them.
// Clicking one opens the file (terminals: ⌘-click, like URLs); file_open.odin says where, and text
// opens in the Files pane at that line.
//
// Detection is a pure byte scan (it runs on words being drawn); a bare name with no folder counts
// in prose only with a line number ("Foo.m:23"), so "e.g." and "v1.2" stay text. Resolution happens
// on click: the session's folder, then the repository top, then a unique file of that name in the
// repository.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"

FILE_LINK_SCHEME :: "diri-file:"

File_Ref :: struct {
	path: string,
	line: i32, // 1-based, 0 = none
	col:  i32,
}

FILE_LINK_BARE_NAMES :: [?]string{"Makefile", "Dockerfile", "Gemfile", "Rakefile", "Procfile", "Justfile", "Podfile", "Brewfile", "CMakeLists.txt"}

@(private = "file")
fl_path_byte :: #force_inline proc(c: u8) -> bool {
	return c > ' ' && c != '"' && c != '\'' && c != '`' && c != '<' && c != '>' && c != '|' && c != '*' && c != '?' && c != 0x7F
}

@(private = "file")
fl_alpha :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "file")
fl_alnum :: #force_inline proc(c: u8) -> bool {
	return fl_alpha(c) || (c >= '0' && c <= '9')
}

// Trims what surrounds a reference in prose: quotes, brackets, trailing punctuation.
file_ref_trim :: proc(s: string) -> string {
	t := strings.trim_left(s, "([{<'\"`")
	for len(t) > 0 {
		c := t[len(t) - 1]
		if c == '.' || c == ',' || c == ';' || c == '!' || c == '?' || c == '\'' || c == '"' || c == '`' || c == '>' || c == ']' || c == '}' {
			t = t[:len(t) - 1]
			continue
		}
		if c == ')' && strings.count(t, "(") < strings.count(t, ")") {
			t = t[:len(t) - 1]
			continue
		}
		if c == ':' {
			t = t[:len(t) - 1]
			continue
		}
		break
	}
	return t
}

// Parses a reference. `code`: it came from inline code, where a bare "README.md" counts.
file_ref_parse :: proc(s_in: string, code: bool) -> (ref: File_Ref, ok: bool) {
	s := file_ref_trim(s_in)
	if len(s) < 3 || len(s) > 32<<10 do return
	if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
		if len(s) == 0 || s[0] != '/' do return
		if path_drive_len(s[1:]) == 2 do s = s[1:] // file:///C:/x
	} else if path_drive_len(s) == 2 && len(s) > 2 && (s[2] == '/' || s[2] == '\\') {
		// A drive, not a URL scheme ("C://x" has "://").
	} else if strings.contains(s, "://") || strings.has_prefix(s, "mailto:") || strings.has_prefix(s, "@") {
		return
	}
	// Position: "#L12", "#L12C3", "#L12-L20", ":12", ":12:3", ":12-20", and compiler-style
	// "(12:3)" / "(12,3)".
	if strings.has_suffix(s, ")") {
		if op := strings.last_index_byte(s, '('); op > 0 {
			inner := s[op + 1:len(s) - 1]
			sep := strings.index_any(inner, ":,")
			a := sep >= 0 ? inner[:sep] : inner
			b := sep >= 0 ? inner[sep + 1:] : ""
			lv, lok := strconv.parse_int(a)
			cv, cok := strconv.parse_int(b)
			if lok && lv > 0 && (sep < 0 || cok) {
				ref.line, ref.col = i32(lv), sep >= 0 ? i32(cv) : 0
				s = s[:op]
			}
		}
	}
	if ref.line > 0 {
	} else if h := strings.last_index(s, "#L"); h > 0 {
		rest := s[h + 2:]
		n := 0
		for n < len(rest) && rest[n] >= '0' && rest[n] <= '9' do n += 1
		if n > 0 {
			v, _ := strconv.parse_int(rest[:n])
			ref.line = i32(v)
			if n < len(rest) && (rest[n] == 'C' || rest[n] == 'c') {
				m := n + 1
				for m < len(rest) && rest[m] >= '0' && rest[m] <= '9' do m += 1
				cv, _ := strconv.parse_int(rest[n + 1:m])
				ref.col = i32(cv)
			}
			s = s[:h]
		}
	} else {
		// Peel up to two ":N" (or one ":N-M") groups off the end.
		for _ in 0 ..< 2 {
			c := strings.last_index_byte(s, ':')
			if c <= 0 do break
			tail := s[c + 1:]
			if dash := strings.index_byte(tail, '-'); dash > 0 do tail = tail[:dash]
			if len(tail) == 0 do break
			digits := true
			for ch in transmute([]u8)tail do if ch < '0' || ch > '9' do digits = false
			if !digits do break
			v, _ := strconv.parse_int(tail)
			if ref.line > 0 {
				ref.col = ref.line
			}
			ref.line = i32(v)
			s = s[:c]
		}
	}
	if len(s) == 0 do return
	s = path_own(s) // Windows separators
	for i in 0 ..< len(s) do if !fl_path_byte(s[i]) do return
	if strings.has_suffix(s, "/") do return
	sl := strings.last_index_byte(s, '/')
	name := s[sl + 1:]
	has_dir := sl >= 0
	known := false
	for b in FILE_LINK_BARE_NAMES do if name == b do known = true
	if !known {
		dot := strings.last_index_byte(name, '.')
		if dot <= 0 && !(dot == 0 && len(name) > 1 && has_dir) do return // ".env" only inside a folder path
		ext := name[dot + 1:]
		if len(ext) == 0 || len(ext) > 10 || !fl_alpha(ext[0]) do return
		for ch in transmute([]u8)ext do if !fl_alnum(ch) do return
		if dot > 0 && !fl_alnum(name[dot - 1]) && name[dot - 1] != '_' && name[dot - 1] != '-' do return
	}
	// A bare name in prose needs a line number to count.
	if !has_dir && !code && ref.line == 0 do return
	// URL-ish hosts ("example.com/x") have no line and a dotted first segment: leave them.
	if has_dir && !code && ref.line == 0 && s[0] != '/' && s[0] != '~' && s[0] != '.' {
		first := s[:strings.index_byte(s, '/')]
		if strings.index_byte(first, '.') > 0 do return
	}
	ref.path = s
	return ref, true
}

// The token as a link URL ("" when it is not a file reference).
file_ref_url :: proc(tok: string, code: bool) -> string {
	if _, ok := file_ref_parse(tok, code); !ok do return ""
	return strings.concatenate({FILE_LINK_SCHEME, file_ref_trim(tok)}, context.temp_allocator)
}

// Whether a link URL from Markdown points at a local file rather than a web page.
file_link_is_local :: proc(url: string) -> bool {
	if strings.has_prefix(url, FILE_LINK_SCHEME) || strings.has_prefix(url, "file://") do return true
	drive := path_drive_len(url) == 2 && len(url) > 2 && (url[2] == '/' || url[2] == '\\')
	if (!drive && strings.contains(url, "://")) || strings.has_prefix(url, "mailto:") || strings.has_prefix(url, "#") do return false
	if strings.has_prefix(url, "www.") do return false
	_, ok := file_ref_parse(url, true)
	return ok
}

// ── Resolution ───────────────────────────────────────────────────────────────

@(private = "file")
fl_is_file :: proc(p: string) -> bool {
	info, err := os.stat(p, context.temp_allocator)
	return err == nil && info.type == .Regular
}

// Absolute path of `path` seen from `base` (a folder): ~ expands, relative paths try `base`, then
// the repository top, then a unique file in the repository ending with the path. "" when none.
// Runs git and reads the Files index, so main thread only and never on a click: clicks go through
// file_link_open, which does the same steps on a background thread.
file_ref_resolve :: proc(path, base: string) -> string {
	r := fl_resolve_direct(path, base)
	if len(r.abs) > 0 || len(r.root) == 0 do return r.abs
	paths, loaded := fl_index_paths(r.root)
	if !loaded && r.has_top do paths = fl_ls_files(r.root)
	return fl_unique_suffix(r.root, paths, r.p)
}

// Whether a word ⌘-clicked in a terminal is worth looking for, decided on the click: a word that
// isn't is the program's click (mouse reporting, a selection). It is when the prose rule would link
// it (a folder in it, or a line number: "src/x.ts", "Foo.m:23") or when it names a file right there
// ("README.md" in a listing). Stats only, no git: "v1.2" and "foo.bar" stay the program's.
file_ref_term_word :: proc(word, base: string) -> bool {
	ref, ok := file_ref_parse(word, true)
	if !ok do return false
	if _, prose := file_ref_parse(word, false); prose do return true
	p := path_own(ref.path)
	if strings.has_prefix(p, "~/") do return fl_is_file(fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), p[2:]))
	if path_abs(p) do return fl_is_file(p)
	for strings.has_prefix(p, "./") do p = p[2:]
	b := strings.trim_right(path_own(base), "/")
	return len(b) > 0 && fl_is_file(fmt.tprintf("%s/%s", b, p))
}

// What resolution finds without the repository's file list: `abs`, or else where to look for a
// unique file ending with `p` (`root`, "" = nowhere). Stats and `git rev-parse` only, so it is
// safe on any thread.
@(private = "file")
Fl_Direct :: struct {
	abs, root, p: string,
	has_top:      bool, // `root` is a repository top (else the session's folder)
}

@(private = "file")
fl_resolve_direct :: proc(path, base: string) -> (r: Fl_Direct) {
	p := path_own(path)
	if strings.has_prefix(p, "~/") {
		home := os.get_env("HOME", context.temp_allocator)
		if fl_is_file(fmt.tprintf("%s/%s", home, p[2:])) do r.abs = fmt.tprintf("%s/%s", home, p[2:])
		return
	}
	if path_abs(p) && p[0] != '/' { // "C:/x" on Windows: never joined onto base
		if fl_is_file(p) do r.abs = p
		return
	}
	if strings.has_prefix(p, "/") {
		if fl_is_file(p) {
			r.abs = p
			return
		}
		// "/src/x.ts" in a chat often means the repository's src.
		p = p[1:]
	}
	for strings.has_prefix(p, "./") do p = p[2:]
	b := strings.trim_right(path_own(base), "/")
	if len(b) > 0 && fl_is_file(fmt.tprintf("%s/%s", b, p)) {
		r.abs = fmt.tprintf("%s/%s", b, p)
		return
	}
	top := ""
	if len(b) > 0 {
		if t, ok := cp_git(b, {"rev-parse", "--show-toplevel"}); ok do top = t
	}
	if len(top) > 0 && fl_is_file(fmt.tprintf("%s/%s", top, p)) {
		r.abs = fmt.tprintf("%s/%s", top, p)
		return
	}
	// "a/x" / "b/x" from diff headers.
	if (strings.has_prefix(p, "a/") || strings.has_prefix(p, "b/")) && len(top) > 0 && fl_is_file(fmt.tprintf("%s/%s", top, p[2:])) {
		r.abs = fmt.tprintf("%s/%s", top, p[2:])
		return
	}
	r.root = len(top) > 0 ? top : b
	r.p = p
	r.has_top = len(top) > 0
	return
}

// The Files index's paths when it shows `root`. Main thread only (the index is swapped there).
@(private = "file")
fl_index_paths :: proc(root: string) -> (paths: []string, ok: bool) {
	if x := g_fl_test_index; x != nil do return x.root == root ? x.paths[:] : nil, x.root == root
	if g_fv.idx != nil && g_fv.idx.root == root do return g_fv.idx.paths[:], true
	return nil, false
}

// Tests: stands in for the Files index on this thread (g_fv is shared by tests running in parallel).
@(thread_local, private = "file")
g_fl_test_index: ^Files_Index

// Every file git knows in the repository at `top` (tracked and untracked, not ignored).
@(private = "file")
fl_ls_files :: proc(top: string) -> []string {
	out, _ := cp_git(top, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"})
	return strings.split(out, "\x00", context.temp_allocator)
}

@(private = "file")
fl_unique_suffix :: proc(root: string, paths: []string, p: string) -> string {
	hit := ""
	for q in paths {
		if q == p || (strings.has_suffix(q, p) && len(q) > len(p) && q[len(q) - len(p) - 1] == '/') {
			if len(hit) > 0 do return "" // ambiguous
			hit = q
		}
	}
	if len(hit) == 0 do return ""
	return fmt.tprintf("%s/%s", root, hit)
}

// Test seam: intercepts external file launches so unit tests never spawn desktop apps.
file_open_external_hook: proc(abs_path: string)

// Opens a local file in the OS default app (browser for HTML, media player for video, etc.).
// Passes the raw absolute path rather than a hand-concatenated file:// string so spaces and
// special characters resolve cleanly on macOS, Linux, and Windows.
file_open_external :: proc(abs_path: string) -> bool {
	if len(abs_path) == 0 do return false
	if file_open_external_hook != nil {
		file_open_external_hook(abs_path)
		return true
	}
	diri_os_open_url(strings.clone_to_cstring(abs_path, context.temp_allocator))
	return true
}

// What a click does when its link turns out not to be a file.
File_Link_Fallback :: enum u8 {
	None,         // nothing (a word in a terminal)
	Open_Url,     // the URL goes to the system, unless it is a diri-file: link (a Markdown link)
	Clicked_Link, // open_clicked_link with the click's modifiers (a terminal's file:// link)
}

// Opens a link target ("diri-file:x:12", "file:///a/b", or a relative path) from a session whose
// folder is `base`. Returns false when it is not a file reference at all. Finding the file runs
// git (slow to start on Windows), so it happens on a background thread and the file opens when it
// is found; when it is not, `fallback` runs. `act`: what to do with the file instead of opening it;
// `from`: the link, in a chat that scrolls, for a picture to grow out of.
file_link_open :: proc(app: ^App_State, url, base: string, fallback := File_Link_Fallback.None, mods: u32 = 0, act := File_Act.Open, from := Rect{}) -> bool {
	ref, ok := fl_link_ref(url)
	if !ok do return false
	// The same link clicked again while it is being looked for: one search is enough.
	if act == .Open && g_fl.busy && g_fl.busy_url == url && g_fl.busy_base == base do return true
	g_fl.gen += 1
	j := fl_job_new(app, url, base, ref, fallback, mods)
	j.gen, j.act, j.from = g_fl.gen, act, from
	fl_busy_set(url, base)
	fl_dispatch(j)
	return true
}

// file_link_open on this thread (tests). Returns false when nothing could be found.
file_link_open_now :: proc(app: ^App_State, url, base: string) -> bool {
	ref, ok := fl_link_ref(url)
	if !ok do return false
	abs := file_ref_resolve(ref.path, base)
	if len(abs) == 0 do return false
	if as := file_open_as(abs, ref.line); as != .Files do return file_open_shown(app, abs, as, {})
	root, rel := fl_files_root(abs)
	return fl_open_in_files(app, root, rel, ref.line, ref.col)
}

@(private = "file")
fl_link_ref :: proc(url: string) -> (File_Ref, bool) {
	s := url
	if strings.has_prefix(s, FILE_LINK_SCHEME) do s = s[len(FILE_LINK_SCHEME):]
	return file_ref_parse(s, true)
}

// The Files root for `abs`: the repository holding the file, else its folder, and the file's path
// under it. git gives the folder's place in the repository directly, so symlinked or "..'d" paths
// still come out relative. Safe on any thread.
@(private = "file")
fl_files_root :: proc(abs: string) -> (root, rel: string) {
	sl := strings.last_index_byte(abs, '/')
	dir, name := abs[:max(1, sl)], abs[sl + 1:]
	if sl == 2 && path_drive_len(abs) == 2 do dir = abs[:3] // "C:/", not the drive's current folder
	root, rel = dir, name
	if out, gok := cp_git(dir, {"rev-parse", "--show-toplevel", "--show-prefix"}); gok && len(out) > 0 {
		lines := strings.split(out, "\n", context.temp_allocator)
		root = strings.trim_right(lines[0], "\r")
		prefix := len(lines) > 1 ? strings.trim_space(lines[1]) : ""
		rel = strings.concatenate({prefix, name}, context.temp_allocator)
	}
	return
}

@(private = "file")
fl_open_in_files :: proc(app: ^App_State, root, rel: string, line, col: i32) -> bool {
	return diff_view_open_file(app, root, strings.concatenate({root, "/", rel}, context.temp_allocator), line, col)
}

// ── Background resolution ────────────────────────────────────────────────────
// One job per click, through up to two background steps:
//   .Resolve  stats and `git rev-parse` (fl_resolve_direct); if that finds nothing, the main thread
//             searches the Files index when it shows the repository, else
//   .List     `git ls-files` and the search, on the background thread;
//   .Root     (after an index search) the Files root of what was found.
// The Files root is worked out on the background thread at the end of each step that finds the file.
// A newer click supersedes it: its result is dropped when it lands (gen).

@(private = "file")
Fl_Stage :: enum u8 {
	Resolve,
	List,
	Root,
}

@(private = "file")
Fl_Job :: struct {
	project, check_project: bool,
	app:         ^App_State,
	gen:         u64,
	stage:       Fl_Stage,
	// Inputs, heap copies (the click's strings live in the frame's temp memory).
	url, base:   string,
	path:        string,
	line, col:   i32,
	fallback:    File_Link_Fallback,
	mods:        u32,
	act:         File_Act,
	from:        Rect,
	agent:       [64]u8, // the session clicked in: the Files pane opens only while it is in front
	agent_len:   int,
	// Results, heap.
	abs:         string,
	search_root: string,
	search_p:    string,
	has_top:     bool,
	root, rel:   string, // Files root and the path under it (only for files that open there)
}

@(private = "file")
g_fl: struct {
	gen:       u64,
	busy:      bool, // the newest job has not landed
	busy_url:  string, // heap
	busy_base: string, // heap
}

@(private = "file")
fl_set :: proc(dst: ^string, s: string) {
	h := runtime.heap_allocator()
	delete(dst^, h)
	dst^ = strings.clone(s, h)
}

@(private = "file")
fl_busy_set :: proc(url, base: string) {
	g_fl.busy = true
	fl_set(&g_fl.busy_url, url)
	fl_set(&g_fl.busy_base, base)
}

@(private = "file")
fl_job_new :: proc(app: ^App_State, url, base: string, ref: File_Ref, fallback: File_Link_Fallback, mods: u32) -> ^Fl_Job {
	// Heap throughout: the job crosses threads and outlives the frame.
	j := new(Fl_Job, runtime.heap_allocator())
	j.app = app
	fl_set(&j.url, url)
	fl_set(&j.base, base)
	fl_set(&j.path, ref.path)
	j.line, j.col = ref.line, ref.col
	j.fallback, j.mods = fallback, mods
	if app != nil && app.active_agent >= 0 && app.active_agent < app.agent_count {
		j.agent_len = copy(j.agent[:], agent_id(&app.agents[app.active_agent]))
		if changes_source(app,app.active_agent,base) {
			j.project = app.ws_inspect.changes == .Parent || g_dv.multi != nil && g_dv.multi.cwd == base
			j.check_project = !j.project && !app.ws_inspect.is_git_repo && app.ws_inspect.changes == .Unknown
		}
	}
	return j
}

@(private = "file")
fl_job_free :: proc(j: ^Fl_Job) {
	h := runtime.heap_allocator()
	for s in ([]string{j.url, j.base, j.path, j.abs, j.search_root, j.search_p, j.root, j.rel}) do delete(s, h)
	free(j, h)
}

@(private = "file")
fl_needs_root :: proc(j: ^Fl_Job) -> bool {
	return j.act == .Open && file_open_as(j.abs, j.line) == .Files
}

// One background step. Touches only the job.
@(private = "file")
fl_job_step :: proc(j: ^Fl_Job) {
	if j.check_project {
		s := changes_discover(j.base,true)
		j.project, j.check_project = s.kind == .Parent,false
		changes_release(s)
	}
	if j.project {
		rel := path_own(strings.trim_prefix(j.path,"./"))
		if path_abs(rel) do rel = changes_project_rel(j.base,rel)
		if rel == "" do return
		if version, ok := changes_file_version(j.base,rel); !ok || version.id == {} do return
		fl_set(&j.abs,fmt.tprintf("%s/%s",j.base,rel))
		fl_set(&j.root,j.base)
		fl_set(&j.rel,rel)
		return
	}
	switch j.stage {
	case .Resolve:
		r := fl_resolve_direct(j.path, j.base)
		fl_set(&j.abs, r.abs)
		fl_set(&j.search_root, r.root)
		fl_set(&j.search_p, r.p)
		j.has_top = r.has_top
	case .List:
		paths := j.has_top ? fl_ls_files(j.search_root) : nil
		fl_set(&j.abs, fl_unique_suffix(j.search_root, paths, j.search_p))
	case .Root:
	}
	if len(j.abs) > 0 && fl_needs_root(j) {
		root, rel := fl_files_root(j.abs)
		fl_set(&j.root, root)
		fl_set(&j.rel, rel)
	}
}

// After a step, on the main thread: true when another background step is needed (j.stage set).
@(private = "file")
fl_job_next :: proc(j: ^Fl_Job) -> bool {
	if j.stage != .Resolve || len(j.abs) > 0 || len(j.search_root) == 0 do return false
	if paths, loaded := fl_index_paths(j.search_root); loaded {
		fl_set(&j.abs, fl_unique_suffix(j.search_root, paths, j.search_p))
		if len(j.abs) == 0 || !fl_needs_root(j) do return false
		j.stage = .Root
		return true
	}
	if !j.has_top do return false // not a repository: nothing to list
	j.stage = .List
	return true
}

// Tests run the search on their own thread: they don't run the main queue the result lands on.
g_fl_inline: bool

fl_dispatch :: proc(j: ^Fl_Job) {
	if g_fl_inline {
		fl_job_work(j)
		fl_job_done(j)
		return
	}
	diri_os_dispatch_async_bg(fl_job_work, fl_job_done, j)
}

@(private = "file")
fl_job_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	fl_job_step((^Fl_Job)(p))
}

@(private = "file")
fl_job_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Fl_Job)(p)
	if j.gen != g_fl.gen { // a newer click took over
		fl_job_free(j)
		return
	}
	if fl_job_next(j) {
		fl_dispatch(j)
		return
	}
	g_fl.busy = false
	fl_job_land(j.app != nil ? j.app : &g_app, j)
	fl_job_free(j)
	diri_os_request_render()
}

@(private = "file")
fl_job_land :: proc(app: ^App_State, j: ^Fl_Job) {
	if j.project && (!changes_source(app,app.active_agent,j.base) || j.abs == "") do return
	if len(j.abs) == 0 {
		switch j.fallback {
		case .None:
		case .Open_Url:
			if !strings.has_prefix(j.url, FILE_LINK_SCHEME) do diri_os_open_url(strings.clone_to_cstring(j.url, context.temp_allocator))
		case .Clicked_Link:
			open_clicked_link(j.url, j.mods)
		}
		return
	}
	if j.act != .Open {
		file_act_run(j.act, j.abs)
		return
	}
	// Another session came to the front (or this one closed) while the file was looked for.
	src := app.active_agent
	if src < 0 || src >= app.agent_count || agent_id(&app.agents[src]) != string(j.agent[:j.agent_len]) do return
	if as := file_open_as(j.abs, j.line); as != .Files {
		_ = file_open_shown(app, j.abs, as, j.from, scrolls = true)
		return
	}
	_ = fl_open_in_files(app, j.root, j.rel, j.line, j.col)
}

// The background resolution run on this thread, step by step as the app runs it (tests).
fl_resolve_stepped_for_test :: proc(path, base: string) -> (abs, root, rel: string) {
	j := fl_job_new(nil, "", base, File_Ref{path = path}, .None, 0)
	defer fl_job_free(j)
	fl_job_step(j)
	for fl_job_next(j) do fl_job_step(j)
	return strings.clone(j.abs, context.temp_allocator), strings.clone(j.root, context.temp_allocator), strings.clone(j.rel, context.temp_allocator)
}

// fl_files_root for tests.
fl_files_root_for_test :: proc(abs: string) -> (root, rel: string) {return fl_files_root(abs)}

// Opens the Files pane on `root` with `abs` showing at `line`.
diff_view_open_file :: proc(app: ^App_State, root, abs: string, line, col: i32) -> bool {
	rel := abs
	if strings.has_prefix(abs, root) && len(abs) > len(root) && abs[len(root)] == '/' do rel = abs[len(root) + 1:]
	src := app.active_agent
	if src < 0 || src >= app.agent_count do return false
	if row_kind(&app.agents[src]) == .Diff {
		// Already in the pane (a link inside it): stay on its target.
		diff_view_set_mode(app, .Files)
		if !fv_index_lists(rel) do fv_index_request(diff_view_cwd())
		fv_open(rel, line, col)
		return true
	}
	rel_c := strings.clone(rel, context.temp_allocator)
	diff_view_open(app, root, false)
	if diff_agent_idx(app) < 0 do return false
	// A file made since the list was read (a pasted image, one the agent just wrote) isn't in it yet.
	if fv_index_cwd() != diff_view_cwd() || !fv_index_lists(rel_c) do fv_index_request(diff_view_cwd())
	diff_view_set_mode(app, .Files)
	fv_open(rel_c, line, col)
	return true
}

// Files needs a folder. With no project chosen, asks for one and makes it the project; false when
// the person backs out.
files_pick_project :: proc(app: ^App_State, group_idx: ^int) -> bool {
	if group_idx^ == -2 do group_idx^ = ring_group(app)
	if len(group_path(app, group_idx^)) > 0 do return true
	buf: [512]u8
	n := diri_os_pick_folder(raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return false
	group_idx^ = add_or_select_project_folder(app, string(buf[:n]))
	return group_idx^ >= 0
}

// Opens the Files pane on a project's folder: on its own, or right of session `beside`. There is one
// such pane, so one that is open elsewhere moves here.
files_open_project :: proc(app: ^App_State, group_idx: int, beside: string) {
	root := strings.clone(strings.trim_right(group_path(app, group_idx), "/"), context.temp_allocator)
	files_open_folder(app, group_idx, beside, root)
}

files_open_folder :: proc(app: ^App_State, group_idx: int, beside, root: string) {
	if len(root) == 0 do return
	di := diff_agent_idx(app)
	if di < 0 {
		di = diff_agent_alloc(app, group_idx)
		if di < 0 do return
	} else {
		app.agents[di].group = group_idx
		app.agents[di].project_path_len = 0 // filled from the group again (sync_app_from_daemon)
	}
	anchor := find_agent_idx_by_id(app, beside)
	src := anchor >= 0 && anchor != di ? beside : ""
	changes_route(app, root, src, .Uncommitted, project = group_idx)
	diff_view_set_mode(app, .Files)
	fv_index_request(root)
	g_fv.focus = .Tree
	if split_put(app, di, anchor, .Right) do return
	if si, pi := find_split_for_agent(app, di); si >= 0 {
		split_remove_pane(app, si, pi)
	}
	select_agent(app, di)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_file_ref_parse :: proc(t: ^testing.T) {
	Case :: struct {
		s:    string,
		code: bool,
		ok:   bool,
		path: string,
		line: i32,
		col:  i32,
	}
	cases := []Case{
		{"something.m:23", false, true, "something.m", 23, 0},
		{"src/app.ts:42:7,", false, true, "src/app.ts", 42, 7},
		{"(src/app.ts:42)", false, true, "src/app.ts", 42, 0},
		{"src/app.ts#L42", false, true, "src/app.ts", 42, 0},
		{"src/app.ts#L42C3", false, true, "src/app.ts", 42, 3},
		{"diri-odin/src/main.odin", false, true, "diri-odin/src/main.odin", 0, 0},
		{"/Users/x/a.c:7", false, true, "/Users/x/a.c", 7, 0},
		{"~/notes/todo.md", false, true, "~/notes/todo.md", 0, 0},
		{"file:///tmp/a.txt", false, true, "/tmp/a.txt", 0, 0},
		{"a.ts:10-20", false, true, "a.ts", 10, 0},
		{"README.md", true, true, "README.md", 0, 0},
		{"Makefile", true, true, "Makefile", 0, 0},
		{"README.md", false, false, "", 0, 0}, // bare name in prose needs a line
		{"e.g.", false, false, "", 0, 0},
		{"v1.2", true, false, "", 0, 0},
		{"https://x.com/a.ts", false, false, "", 0, 0},
		{"example.com/page.html", false, false, "", 0, 0},
		{"@pierre/trees", true, false, "", 0, 0},
		{"src/", true, false, "", 0, 0},
		{"12:30", false, false, "", 0, 0},
		{"src/main.odin(379:48)", false, true, "src/main.odin", 379, 48},
		{"Foo.cs(12,3):", false, true, "Foo.cs", 12, 3},
		{"C:/x/y.ts:12", false, true, "C:/x/y.ts", 12, 0},
		{"file:///C:/x/a.txt", false, true, "C:/x/a.txt", 0, 0},
		{"C://x//y.ts:4", false, true, "C://x//y.ts", 4, 0},
	}
	for c in cases {
		r, ok := file_ref_parse(c.s, c.code)
		testing.expectf(t, ok == c.ok, "%q ok=%v", c.s, ok)
		if !ok || !c.ok do continue
		testing.expect_value(t, r.path, c.path)
		testing.expect_value(t, r.line, c.line)
		testing.expect_value(t, r.col, c.col)
	}
	when ODIN_OS == .Windows {
		// Claude Code on Windows prints backslash paths.
		win := []Case{
			{`C:\x\y.ts:12:3`, false, true, "C:/x/y.ts", 12, 3},
			{`C:\x\y.ts`, false, true, "C:/x/y.ts", 0, 0},
			{`(C:\Users\a\src\app.ts:42),`, false, true, "C:/Users/a/src/app.ts", 42, 0},
			{`src\app.ts:7`, false, true, "src/app.ts", 7, 0},
			{`C:\x\`, true, false, "", 0, 0},
		}
		for c in win {
			r, ok := file_ref_parse(c.s, c.code)
			testing.expectf(t, ok == c.ok, "%q ok=%v", c.s, ok)
			if !ok || !c.ok do continue
			testing.expect_value(t, r.path, c.path)
			testing.expect_value(t, r.line, c.line)
			testing.expect_value(t, r.col, c.col)
		}
		testing.expect(t, file_link_is_local(`C:\x\y.ts:3`), "drive path is local")
	}
	testing.expect(t, file_link_is_local("src/a.ts#L3") && file_link_is_local("diri-file:a.m:2") && file_link_is_local("C://x//y.ts:4"), "local links")
	testing.expect(t, !file_link_is_local("https://diri.sh") && !file_link_is_local("#heading"), "web links")
}

@(test)
test_file_ref_resolve :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("links")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/pkg/sub", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/pkg/sub/thing.m", repo), transmute([]u8)string("x\n"))
	sub := fmt.tprintf("%s/pkg", repo)
	// Relative to the session folder, then to the repository top, then by unique name.
	testing.expect(t, strings.has_suffix(file_ref_resolve("sub/thing.m", sub), "/pkg/sub/thing.m"), "relative to base")
	testing.expect(t, strings.has_suffix(file_ref_resolve("a.txt", sub), "/a.txt"), "relative to the top")
	testing.expect(t, strings.has_suffix(file_ref_resolve("thing.m", repo), "/pkg/sub/thing.m"), "unique name")
	testing.expect(t, strings.has_suffix(file_ref_resolve("./b/pkg/sub/thing.m", repo), "/pkg/sub/thing.m"), "diff b/ prefix")
	testing.expect_value(t, file_ref_resolve("nope.m", repo), "")
	// A terminal ⌘-click claims a word only when it is plausibly a file.
	testing.expect(t, file_ref_term_word("a.txt", repo), "a file in the folder")
	testing.expect(t, file_ref_term_word("./a.txt", repo), "./ and a file in the folder")
	testing.expect(t, file_ref_term_word("sub/thing.m", sub), "a folder in it")
	testing.expect(t, file_ref_term_word("thing.m:3", repo), "a line number")
	testing.expect(t, file_ref_term_word(fmt.tprintf("%s/pkg/sub/thing.m", repo), "/"), "absolute")
	testing.expect(t, !file_ref_term_word("thing.m", repo), "a bare name that isn't in the folder")
	testing.expect(t, !file_ref_term_word("foo.bar", repo), "foo.bar")
	testing.expect(t, !file_ref_term_word("console.log", repo), "console.log")
	testing.expect(t, !file_ref_term_word("v1.2", repo), "v1.2")
	testing.expect(t, !file_ref_term_word("hello", repo), "a word")
	abs := fmt.tprintf("%s/pkg/sub/thing.m", repo)
	testing.expect_value(t, path_clean(file_ref_resolve(abs, sub)), path_clean(abs))
	fl_test_stepped_matches_sync(t, repo, sub, abs)
	when ODIN_OS == .Windows {
		back, _ := strings.replace_all(abs, "/", `\`, context.temp_allocator)
		testing.expect(t, path_same(file_ref_resolve(back, sub), path_clean(abs)), "backslash absolute path")
		back_base, _ := strings.replace_all(sub, "/", `\`, context.temp_allocator)
		testing.expect(t, path_same(file_ref_resolve(`sub\thing.m`, back_base), path_clean(abs)), "backslash relative path and base")
		// An absolute path that isn't there is not looked for under the session's folder.
		_ = os.write_entire_file(fmt.tprintf("%s/pkg/gone.m", repo), transmute([]u8)string("x\n"))
		testing.expect_value(t, file_ref_resolve("C:/no-such-dir/pkg/gone.m", repo), "")
	}
}

// The background steps a click runs (file_link_open) find what file_ref_resolve finds, and the
// Files root file_link_open_now would open, with and without a Files index for the repository.
@(private = "file")
fl_test_stepped_matches_sync :: proc(t: ^testing.T, repo, sub, abs: string) {
	Case :: struct {
		path, base: string,
	}
	cases := []Case{
		{"sub/thing.m", sub}, // base
		{"a.txt", sub}, // repository top
		{"thing.m", repo}, // unique name: git ls-files, or the index
		{"./b/pkg/sub/thing.m", repo},
		{"/pkg/sub/thing.m", repo},
		{"nope.m", repo},
		{abs, sub},
		{"cinema.html", repo}, // opens externally: no Files root
		{"thing.m", ""},
	}
	_ = os.write_entire_file(fmt.tprintf("%s/pkg/cinema.html", repo), transmute([]u8)string("<p>\n"))
	top, _ := cp_git(repo, {"rev-parse", "--show-toplevel"})
	idx := Files_Index{root = top}
	defer delete(idx.paths)
	append(&idx.paths, "a.txt", "pkg/sub/thing.m", "pkg/cinema.html")
	for with_index in ([]bool{false, true}) {
		g_fl_test_index = with_index ? &idx : nil
		defer g_fl_test_index = nil
		for c in cases {
			want := file_ref_resolve(c.path, c.base)
			abs_got, root, rel := fl_resolve_stepped_for_test(c.path, c.base)
			testing.expectf(t, abs_got == want, "%q from %q (index %v): %q, want %q", c.path, c.base, with_index, abs_got, want)
			if len(want) == 0 || file_open_as(want) != .Files {
				testing.expectf(t, len(root) == 0 && len(rel) == 0, "%q: no Files root (%q %q)", c.path, root, rel)
				continue
			}
			wroot, wrel := fl_files_root_for_test(want)
			testing.expect_value(t, root, wroot)
			testing.expect_value(t, rel, wrel)
		}
	}
	testing.expect(t, len(file_ref_resolve("cinema.html", repo)) > 0, "the html file is found")
}

@(private = "file")
g_fl_test_ext_opened: [1024]u8
@(private = "file")
g_fl_test_ext_len: int

@(private = "file")
fl_test_capture_external :: proc(abs_path: string) {
	g_fl_test_ext_len = copy(g_fl_test_ext_opened[:], abs_path)
}

@(test)
test_file_links_open_outside :: proc(t: ^testing.T) {
	repo := cp_test_make_repo("ext-links")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/v2", repo))
	_ = os.make_directory_all(fmt.tprintf("%s/out", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/v2/cinema_studio.html", repo), transmute([]u8)string("<!doctype html>\n<h1>hi</h1>\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/out/diri-launch-x.webm", repo), []u8{0, 0, 0, 0x18, 'f', 't', 'y', 'p'})

	sync.mutex_lock(&g_dterm_test_mu) // swaps file_open_external_hook
	defer sync.mutex_unlock(&g_dterm_test_mu)
	prev_hook := file_open_external_hook
	file_open_external_hook = fl_test_capture_external
	defer {
		file_open_external_hook = prev_hook
		g_fl_test_ext_len = 0
	}

	app := new(App_State)
	defer free(app)
	g_fl_test_ext_len = 0
	testing.expect(t, file_link_open_now(app, "diri-file:cinema_studio.html", repo), "html with no session to open beside opens externally")
	testing.expect(t, strings.has_suffix(string(g_fl_test_ext_opened[:g_fl_test_ext_len]), "/v2/cinema_studio.html"), "html path sent to default app")

	g_fl_test_ext_len = 0
	if !file_is_playable_video("diri-launch-x.webm") { // Linux with ffmpeg plays it over the window (file_view_tests.odin)
		testing.expect(t, file_link_open_now(app, "diri-file:diri-launch-x.webm", repo), "a video Diri can't play opens externally")
		testing.expect(t, strings.has_suffix(string(g_fl_test_ext_opened[:g_fl_test_ext_len]), "/out/diri-launch-x.webm"), "its path sent to default app")
	}

	// Explicit line number in HTML does not launch externally (attempts Files pane instead).
	g_fl_test_ext_len = 0
	_ = file_link_open_now(app, "diri-file:cinema_studio.html:2", repo)
	testing.expect_value(t, g_fl_test_ext_len, 0)
}

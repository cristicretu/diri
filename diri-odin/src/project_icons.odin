package diri

import "base:runtime"
import "core:encoding/base64"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// ── Project icons ────────────────────────────────────────────────────────────
// The sidebar, scope menu and ⌘P draw a project's real icon (favicon, app icon, logo) instead of its
// letter tile when the repo has one. Nothing here knows a framework: candidates are image files whose
// name or folder looks like an icon (tracked files via git ls-files, so build output never counts; a
// shallow bounded walk outside git), plus any image an HTML/manifest/package file points at from
// near the word "icon" (<link rel="icon" href>, "icon": "build/icon.png", Next metadata icons,
// inline data: URIs). Each candidate is scored by name, depth, format, folder (tests, fixtures,
// vendor, docs and big icon-set folders sink) and, for the best few, the real pixel size and
// aspect (wordmarks lose). The winner is decoded once off the main thread to a 64 px PNG in
// ~/.diri-odin/favicons/projects/<hash>.png, with a sidecar naming the source and its mtime; it
// is reused until the source changes or it is three days old. The main thread only scans a small
// table and uploads the PNG to the image atlas once. Local files only: no network fetches.

when NATIVE_PLATFORM {
	foreign import project_icon_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign project_icon_lib {
		diri_os_image_file_size   :: proc(path: cstring, out_w, out_h: ^i32) -> i32 ---
		diri_os_icon_file_to_png  :: proc(src_path, dst_path: cstring) -> i32 ---
		diri_os_icon_bytes_to_png :: proc(bytes: [^]u8, n: i32, dst_path: cstring) -> i32 ---
	}
}

PROJECT_ICON_MAX :: 48
PROJECT_ICON_PATH_CAP :: 400
PROJECT_ICON_STALE_SEC :: 3 * 24 * 3600
PROJECT_ICON_WALK_DEPTH :: 4
PROJECT_ICON_WALK_MAX :: 4000
PROJECT_ICON_POINTER_MAX :: 24
PROJECT_ICON_PROBE :: 6

// ── Discovery (pure; any thread) ─────────────────────────────────────────────

Project_Icon_Candidate :: struct {
	rel:   string, // repo-relative path of the image, or of the file holding a data: URI
	data:  []u8,   // decoded inline image (data: URI); nil for files
	score: f32,
}

@(private = "file")
pi_lower :: proc(s: string) -> string {
	return strings.to_lower(s, context.temp_allocator)
}

@(private = "file")
pi_contains_fold :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 do return true
	outer: for i in 0 ..= len(hay) - len(needle) {
		for k in 0 ..< len(needle) {
			c := hay[i + k]
			if c >= 'A' && c <= 'Z' do c += 32
			if c != needle[k] do continue outer
		}
		return true
	}
	return false
}

@(private = "file")
pi_base :: proc(p: string) -> string {
	i := strings.last_index_byte(p, '/')
	return i < 0 ? p : p[i + 1:]
}

@(private = "file")
pi_dir :: proc(p: string) -> string {
	i := strings.last_index_byte(p, '/')
	return i < 0 ? "" : p[:i]
}

@(private = "file")
pi_join :: proc(a, b: string) -> string {
	if len(a) == 0 do return b
	if len(b) == 0 do return a
	return strings.concatenate({a, "/", b}, context.temp_allocator)
}

// Lowercased extension with its dot ("" when none).
@(private = "file")
pi_ext :: proc(p: string) -> string {
	b := pi_base(p)
	i := strings.last_index_byte(b, '.')
	return i <= 0 ? "" : pi_lower(b[i:])
}

project_icon_is_image :: proc(p: string) -> bool {
	switch pi_ext(p) {
	case ".png", ".svg", ".ico", ".icns", ".jpg", ".jpeg", ".webp", ".gif":
		return true
	}
	return false
}

// Files that commonly point at the project's icon from near the word "icon".
project_icon_is_pointer_file :: proc(p: string) -> bool {
	b := pi_lower(pi_base(p))
	switch b {
	case "index.html", "app.html", "manifest.json", "site.webmanifest", "manifest.webmanifest", "package.json",
	     "tauri.conf.json", "electron-builder.json", "layout.tsx", "layout.jsx", "layout.ts", "layout.js", "root.tsx",
	     "__root.tsx", "_document.tsx", "nuxt.config.ts", "app.json":
		return true
	}
	return strings.has_suffix(b, ".webmanifest")
}

@(private = "file")
pi_seg_penalty :: proc(seg: string) -> f32 {
	if len(seg) > 1 && seg[0] == '.' do return 60 // .output, .next, .vercel: build output and tooling
	switch pi_lower(seg) {
	case "node_modules", "vendor", "vendored", "third_party", "third-party", "thirdparty", "external", "deps", "pods":
		return 80
	case "test", "tests", "__tests__", "spec", "specs", "fixture", "fixtures", "__fixtures__", "testdata", "mocks",
	     "__mocks__", "e2e", "example", "examples", "sample", "samples", "demo", "demos", "storybook", ".storybook",
	     "stories", "coverage", "snapshots", "__snapshots__", "templates", "template", "scripts":
		return 60
	case "docs", "doc", "documentation", "landing", "marketing", "blog", "emails", "email", "images", "img", "screenshots":
		return 25
	case "packages", "libs", "lib", "crates":
		return 10
	}
	return 0
}

// Name/location/format score for one repo-relative image path; ok=false when it does not look like
// an icon at all. dir_images = image files in the same folder (icon-set decoys have dozens).
project_icon_score_path :: proc(rel, project: string, dir_images: int, pointed: bool) -> (score: f32, ok: bool) {
	base := pi_lower(pi_base(rel))
	ext := pi_ext(rel)
	stem := base[:len(base) - len(ext)]
	dir := pi_lower(pi_dir(rel))
	parent := pi_base(dir)

	name: f32 = 0
	switch {
	case strings.has_prefix(stem, "favicon"):
		name = 100
	case strings.has_prefix(stem, "apple-touch-icon"):
		name = 92
	case strings.has_suffix(parent, ".appiconset"):
		name = 90
	case ext == ".icns":
		name = 88
	case stem == "icon" || strings.has_prefix(stem, "icon-") || strings.has_prefix(stem, "icon_") ||
	     strings.has_prefix(stem, "icon@") || strings.has_prefix(stem, "app-icon") || strings.has_prefix(stem, "appicon") ||
	     strings.has_prefix(stem, "app_icon"):
		name = 85
	case strings.has_suffix(parent, ".iconset") || parent == "app-icon" || parent == "appicon" || parent == "icons" && pi_contains_fold(dir, "tauri"):
		name = 80
	case strings.has_prefix(stem, "ic_launcher"):
		name = 75
	case len(project) >= 3 && pi_contains_fold(stem, project) && (pi_contains_fold(stem, "icon") || pi_contains_fold(stem, "logo") || stem == project):
		name = 72
	case pi_contains_fold(stem, "logo"):
		name = 60
	}
	if pointed do name = max(name, 70) + 30
	if name <= 0 do return 0, false

	s := name
	depth := 0
	segs := strings.split(dir, "/", context.temp_allocator)
	if len(dir) > 0 {
		depth = len(segs)
		for seg, i in segs {
			s -= pi_seg_penalty(seg)
			// Monorepos: the main web/app package outranks docs, admin and libraries.
			if (seg == "apps" || seg == "packages") && i + 1 < len(segs) {
				switch segs[i + 1] {
				case "web", "app", "www", "frontend", "client", "site", "desktop":
					s += 8
				}
			}
		}
	}
	s -= f32(depth) * 3
	in_set := strings.has_suffix(parent, ".appiconset") || strings.has_suffix(parent, ".iconset") || strings.has_prefix(parent, "mipmap")
	if dir_images > 20 && !in_set && !pointed do s -= 50

	for v in ([]string{"dark", "white", "light", "tinted", "mono", "maskable", "inverse", "outline", "black", "small", "beta", "dev-", "staging"}) {
		if pi_contains_fold(stem, v) {
			s -= 8
			break
		}
	}
	switch ext {
	case ".icns":
		s += 6
	case ".svg", ".png":
		s += 4
	case ".ico":
		s += 2
	case ".jpg", ".jpeg":
		s -= 6
	case ".gif":
		s -= 10
	}
	s -= f32(len(stem)) * 0.05 // ties: favicon.svg over favicon-rounded.svg
	return s, true
}

// Adjusts a score once the real pixel size is known (0 = unknown).
project_icon_score_size :: proc(score: f32, w, h: int) -> f32 {
	if w <= 0 || h <= 0 do return score
	s := score
	lo, hi := f32(min(w, h)), f32(max(w, h))
	if hi / lo > 1.25 do s -= 45 // wordmark / banner, not an icon
	switch {
	case hi < 32:
		s -= 20
	case hi < 64:
		s -= 10 // blurry at the 28 px it is drawn at
	case hi >= 256:
		s += 8
	case hi >= 128:
		s += 6
	case hi >= 64:
		s += 3
	}
	return s
}

// Image references in a text file that sit within reach of the word "icon": quoted paths ending in an
// image extension, and data:image URIs.
project_icon_extract_refs :: proc(text: string, out: ^[dynamic]string) {
	i := 0
	for i < len(text) {
		q := text[i]
		if q != '"' && q != '\'' && q != '`' {
			i += 1
			continue
		}
		limit := min(len(text), i + 1 + 256 * 1024)
		j := i + 1
		for j < limit && text[j] != q && (text[j] != '\n' || q == '`') do j += 1
		if j >= limit || text[j] != q {
			i += 1
			continue
		}
		content := text[i + 1:j]
		is_data := strings.has_prefix(content, "data:image/")
		is_path := false
		if !is_data && len(content) > 0 && len(content) < 512 && !strings.contains_any(content, " \t<>{}") {
			p := content
			if k := strings.index_any(p, "?#"); k >= 0 do p = p[:k]
			is_path = project_icon_is_image(p)
		}
		if is_data || is_path {
			lo, hi := max(0, i - 160), min(len(text), j + 160)
			if pi_contains_fold(text[lo:i], "icon") || pi_contains_fold(text[j:hi], "icon") || (is_path && pi_contains_fold(content, "icon")) {
				append(out, content)
			}
			i = j + 1
			continue
		}
		i += 1
	}
}

// "a/./b/../c" -> "a/c"; "" when it climbs out of the repo.
@(private = "file")
pi_clean :: proc(p: string) -> string {
	parts := make([dynamic]string, 0, 8, context.temp_allocator)
	for seg in strings.split(p, "/", context.temp_allocator) {
		switch seg {
		case "", ".":
		case "..":
			if len(parts) == 0 do return ""
			pop(&parts)
		case:
			append(&parts, seg)
		}
	}
	return strings.join(parts[:], "/", context.temp_allocator)
}

// Decodes a data:image URI (base64 or percent-encoded) into temp memory.
project_icon_decode_data_uri :: proc(uri: string) -> []u8 {
	comma := strings.index_byte(uri, ',')
	if comma < 0 do return nil
	meta, body := uri[:comma], uri[comma + 1:]
	if strings.has_suffix(meta, ";base64") {
		out, err := base64.decode(body, allocator = context.temp_allocator)
		return err == nil ? out : nil
	}
	out := make([dynamic]u8, 0, len(body), context.temp_allocator)
	hexv :: proc(c: u8) -> int {
		switch c {
		case '0' ..= '9':
			return int(c - '0')
		case 'a' ..= 'f':
			return int(c - 'a' + 10)
		case 'A' ..= 'F':
			return int(c - 'A' + 10)
		}
		return -1
	}
	for k := 0; k < len(body); k += 1 {
		c := body[k]
		if c == '%' && k + 2 < len(body) {
			a, b := hexv(body[k + 1]), hexv(body[k + 2])
			if a >= 0 && b >= 0 {
				append(&out, u8(a * 16 + b))
				k += 2
				continue
			}
		}
		append(&out, c)
	}
	return out[:]
}

// Repo-relative image paths (and pointer files) under root: git ls-files when root is in a repo,
// otherwise a bounded walk that skips dot folders and build output.
project_icon_list_files :: proc(root: string) -> []string {
	out := make([dynamic]string, 0, 64, context.temp_allocator)
	if git := workspace_find_bin("git"); len(git) > 0 && pi_in_git_repo(root) {
		cmd := []string{
			git, "-c", "core.fsmonitor=false", "ls-files", "-z", "--cached", "--",
			":(icase)*.png", ":(icase)*.svg", ":(icase)*.ico", ":(icase)*.icns", ":(icase)*.jpg", ":(icase)*.jpeg",
			":(icase)*.webp", "*.html", "*.webmanifest", "*manifest.json", "*package.json", "*tauri.conf.json",
			"*electron-builder.json", "*layout.tsx", "*layout.jsx", "*layout.ts", "*layout.js", "*root.tsx",
			"*_document.tsx", "*nuxt.config.ts", "*app.json",
		}
		st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = root, command = cmd}, context.temp_allocator)
		if err == nil && st.exited && st.exit_code == 0 {
			for p in strings.split(string(stdout), "\x00", context.temp_allocator) {
				if len(p) == 0 do continue
				if project_icon_is_image(p) || project_icon_is_pointer_file(p) do append(&out, p)
			}
			return out[:]
		}
	}
	Dir :: struct {
		rel:   string,
		depth: int,
	}
	queue := make([dynamic]Dir, 0, 32, context.temp_allocator)
	append(&queue, Dir{"", 0})
	seen := 0
	for qi := 0; qi < len(queue) && seen < PROJECT_ICON_WALK_MAX; qi += 1 {
		d := queue[qi]
		fis, err := os.read_all_directory_by_path(pi_join(root, d.rel), context.temp_allocator)
		if err != nil do continue
		for fi in fis {
			seen += 1
			if len(fi.name) == 0 || fi.name[0] == '.' do continue
			rel := pi_join(d.rel, fi.name)
			if fi.type == .Directory {
				if d.depth + 1 >= PROJECT_ICON_WALK_DEPTH do continue
				switch fi.name {
				case "node_modules", "target", "build", "dist", "out", "DerivedData", "Pods", "vendor", "coverage", "venv",
				     "__pycache__", "tmp":
					continue
				}
				append(&queue, Dir{rel, d.depth + 1})
			} else if project_icon_is_image(fi.name) || project_icon_is_pointer_file(fi.name) {
				append(&out, rel)
			}
		}
	}
	return out[:]
}

// A .git (dir or worktree file) at root or above: only then is spawning git worth it.
@(private = "file")
pi_in_git_repo :: proc(root: string) -> bool {
	d := strings.trim_right(root, "/")
	for len(d) > 0 {
		if os.exists(pi_join(d, ".git")) do return true
		i := strings.last_index_byte(d, '/')
		if i <= 0 do break
		d = d[:i]
	}
	return false
}

@(private = "file")
pi_project_name :: proc(root: string) -> string {
	r := strings.trim_right(root, "/")
	return pi_lower(pi_base(r))
}

// All icon candidates for root, best first (temp memory). Probes the pixel size of the best few.
project_icon_candidates :: proc(root: string) -> []Project_Icon_Candidate {
	files := project_icon_list_files(root)
	project := pi_project_name(root)
	present := make(map[string]bool, len(files), context.temp_allocator)
	dir_images := make(map[string]int, 32, context.temp_allocator)
	pointers := make([dynamic]string, 0, 8, context.temp_allocator)
	for f in files {
		present[f] = true
		if project_icon_is_image(f) {
			dir_images[pi_dir(f)] += 1
		} else if strings.count(f, "/") < PROJECT_ICON_WALK_DEPTH {
			append(&pointers, f)
		}
	}

	// Images some HTML/manifest/package file names as its icon.
	pointed := make(map[string]bool, 8, context.temp_allocator)
	cands := make([dynamic]Project_Icon_Candidate, 0, 16, context.temp_allocator)
	slice.sort_by(pointers[:], proc(a, b: string) -> bool {return strings.count(a, "/") < strings.count(b, "/")})
	refs := make([dynamic]string, 0, 8, context.temp_allocator)
	for pf, pi in pointers {
		if pi >= PROJECT_ICON_POINTER_MAX do break
		fi, serr := os.stat(pi_join(root, pf), context.temp_allocator)
		if serr != nil || fi.size <= 0 || fi.size > 512 * 1024 do continue
		raw, rerr := os.read_entire_file_from_path(pi_join(root, pf), context.temp_allocator)
		if rerr != nil do continue
		clear(&refs)
		project_icon_extract_refs(string(raw), &refs)
		dir := pi_dir(pf)
		for ref in refs {
			if strings.has_prefix(ref, "data:") {
				if data := project_icon_decode_data_uri(ref); len(data) > 0 {
					sc, _ := project_icon_score_path(pf, project, 0, true)
					append(&cands, Project_Icon_Candidate{rel = pf, data = data, score = sc - 6})
				}
				continue
			}
			r := ref
			if k := strings.index_any(r, "?#"); k >= 0 do r = r[:k]
			if strings.has_prefix(r, "//") || strings.contains(r, "://") do continue
			tries: [5]string
			if strings.has_prefix(r, "/") {
				tries = {pi_join(dir, pi_join("public", r[1:])), pi_join(dir, r[1:]), pi_join(pi_dir(dir), pi_join("public", r[1:])), pi_join(dir, pi_join("static", r[1:])), r[1:]}
			} else {
				tries = {pi_join(dir, r), pi_join(dir, pi_join("public", r)), pi_join(dir, pi_join("src", r)), "", ""}
			}
			for t in tries {
				c := pi_clean(t)
				if len(c) > 0 && present[c] {
					pointed[c] = true
					break
				}
			}
		}
	}

	for f in files {
		if !project_icon_is_image(f) do continue
		sc, ok := project_icon_score_path(f, project, dir_images[pi_dir(f)], pointed[f])
		if ok do append(&cands, Project_Icon_Candidate{rel = f, score = sc})
	}
	by_score :: proc(a, b: Project_Icon_Candidate) -> bool {return a.score > b.score}
	slice.sort_by(cands[:], by_score)
	when NATIVE_PLATFORM {
		for i in 0 ..< min(len(cands), PROJECT_ICON_PROBE) {
			c := &cands[i]
			if c.data != nil do continue
			w, h: i32
			if diri_os_image_file_size(strings.clone_to_cstring(pi_join(root, c.rel), context.temp_allocator), &w, &h) == 1 {
				c.score = project_icon_score_size(c.score, int(w), int(h))
			} else {
				c.score -= 40 // unreadable
			}
		}
		slice.sort_by(cands[:], by_score)
	}
	return cands[:]
}

// ── Resolve + disk cache (background thread) ────────────────────────────────

Project_Icon_Result :: struct {
	ok:         bool,
	from_cache: bool,
	src:        string, // repo-relative source ("" when none found)
}

project_icon_key :: proc(root: string) -> u64 {
	return hash.fnv64a(transmute([]u8)strings.trim_right(root, "/"))
}

project_icon_cache_dir :: proc() -> string {
	return strings.concatenate({os.get_env("HOME", context.temp_allocator), "/.diri-odin/favicons/projects"}, context.temp_allocator)
}

project_icon_png_path :: proc(cache_dir: string, root: string) -> string {
	hex := "0123456789abcdef"
	k := project_icon_key(root)
	b: [16]u8
	for i in 0 ..< 16 do b[i] = hex[(k >> u64(60 - 4 * i)) & 0xF]
	return strings.concatenate({cache_dir, "/", string(b[:]), ".png"}, context.temp_allocator)
}

@(private = "file")
pi_mtime :: proc(path: string) -> i64 {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return -1
	return time.to_unix_seconds(fi.modification_time)
}

// Cached icon for root when its source is unchanged and the check is recent; otherwise discovers,
// decodes and caches a new one. Writes <png> and <png>.meta ("src\nmtime\nchecked\n").
project_icon_resolve :: proc(root, cache_dir: string, now_unix: i64) -> Project_Icon_Result {
	png := project_icon_png_path(cache_dir, root)
	meta := strings.concatenate({png, ".meta"}, context.temp_allocator)
	if raw, err := os.read_entire_file_from_path(meta, context.temp_allocator); err == nil {
		lines := strings.split(string(raw), "\n", context.temp_allocator)
		if len(lines) >= 3 {
			src := lines[0]
			mt, _ := strconv_i64(lines[1])
			checked, _ := strconv_i64(lines[2])
			if now_unix - checked < PROJECT_ICON_STALE_SEC {
				if len(src) == 0 do return {from_cache = true}
				if pi_mtime(pi_join(root, src)) == mt && pi_mtime(png) >= 0 do return {ok = true, from_cache = true, src = src}
			}
		}
	}
	_ = os.make_directory_all(cache_dir)
	cands := project_icon_candidates(root)
	res: Project_Icon_Result
	cpng := strings.clone_to_cstring(png, context.temp_allocator)
	for c, i in cands {
		if i >= 4 do break
		ok: bool
		when NATIVE_PLATFORM { // .svg only on macOS so far
			if c.data != nil {
				ok = diri_os_icon_bytes_to_png(raw_data(c.data), i32(len(c.data)), cpng) == 1
			} else {
				ok = diri_os_icon_file_to_png(strings.clone_to_cstring(pi_join(root, c.rel), context.temp_allocator), cpng) == 1
			}
		}
		if ok {
			res = {ok = true, src = c.rel}
			break
		}
	}
	if !res.ok do _ = os.remove(png)
	mt := res.ok ? pi_mtime(pi_join(root, res.src)) : 0
	body := strings.concatenate({res.src, "\n", i64_str(mt), "\n", i64_str(now_unix), "\n"}, context.temp_allocator)
	_ = os.write_entire_file(meta, transmute([]u8)body)
	return res
}

@(private = "file")
strconv_i64 :: proc(s: string) -> (v: i64, ok: bool) {
	neg := false
	t := s
	if len(t) > 0 && t[0] == '-' {
		neg = true
		t = t[1:]
	}
	if len(t) == 0 do return 0, false
	for c in transmute([]u8)t {
		if c < '0' || c > '9' do return 0, false
		v = v * 10 + i64(c - '0')
	}
	return neg ? -v : v, true
}

@(private = "file")
i64_str :: proc(v: i64) -> string {
	b := make([]u8, 24, context.temp_allocator)
	n := len(b)
	x := v < 0 ? -v : v
	for {
		n -= 1
		b[n] = u8('0' + x % 10)
		x /= 10
		if x == 0 do break
	}
	if v < 0 {
		n -= 1
		b[n] = '-'
	}
	return string(b[n:])
}

// ── Main-thread table ───────────────────────────────────────────────────────

Project_Icon_State :: enum u8 {
	Unknown,
	Resolving,
	Uploading,
	Ready,
	None,
}

Project_Icon_Entry :: struct {
	key:   u64,
	state: Project_Icon_State,
	png:   [PROJECT_ICON_PATH_CAP]u8, // NUL-terminated
	uv:    [4]f32,
}

Project_Icon_Table :: struct {
	entries:  [PROJECT_ICON_MAX]Project_Icon_Entry,
	count:    int,
	job:      int, // entry index being resolved, -1 = idle
	job_root: [PROJECT_ICON_PATH_CAP]u8,
	job_len:  int,
	job_ok:   bool,
	job_ms:   f64,
}

g_project_icons := Project_Icon_Table{job = -1}

@(private = "file")
project_icon_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	t := &g_project_icons
	root := string(t.job_root[:t.job_len])
	t0 := time.tick_now()
	r := project_icon_resolve(root, project_icon_cache_dir(), time.to_unix_seconds(time.now()))
	t.job_ms = time.duration_milliseconds(time.tick_since(t0))
	t.job_ok = r.ok
}

@(private = "file")
project_icon_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	t := &g_project_icons
	if t.job >= 0 && t.job < t.count {
		e := &t.entries[t.job]
		e.state = t.job_ok ? .Uploading : .None
	}
	t.job = -1
	diri_os_request_render()
}

// Atlas UVs of the project's icon once it is ready. Cheap enough for draw code: one hash of the path
// and a short scan; starts at most one background resolve at a time. resolve=false only reports
// icons already known (⌘P folder rows must not start a repo scan for every result).
project_icon_uv :: proc(root: string, resolve := true) -> (uv: [4]f32, ok: bool) {
	if len(root) == 0 || len(root) >= PROJECT_ICON_PATH_CAP - 64 do return
	t := &g_project_icons
	key := project_icon_key(root)
	e: ^Project_Icon_Entry
	for i in 0 ..< t.count {
		if t.entries[i].key == key {
			e = &t.entries[i]
			break
		}
	}
	if e == nil {
		if !resolve || t.count >= PROJECT_ICON_MAX do return
		e = &t.entries[t.count]
		e^ = {key = key}
		t.count += 1
	}
	switch e.state {
	case .Ready:
		// Ask the atlas every time: when it fills up it starts over and the icon moves (or reloads).
		w, h, u0, v0, u1, v1: f32
		switch diri_os_image_slot(cstring(raw_data(e.png[:])), &w, &h, &u0, &v0, &u1, &v1) {
		case 1:
			e.uv = {u0, v0, u1, v1}
			return e.uv, true
		case -1:
			e.state = .None
		}
		return
	case .None, .Resolving:
		return
	case .Unknown:
		if t.job >= 0 do return
		png := project_icon_png_path(project_icon_cache_dir(), root)
		n := min(len(png), PROJECT_ICON_PATH_CAP - 1)
		copy(e.png[:n], png[:n])
		e.png[n] = 0
		t.job_len = copy(t.job_root[:], root)
		t.job = int(uintptr(e) - uintptr(&t.entries[0])) / size_of(Project_Icon_Entry)
		t.job_ok = false
		e.state = .Resolving
		diri_os_dispatch_async_bg(project_icon_work, project_icon_done, nil)
		return
	case .Uploading:
		w, h, u0, v0, u1, v1: f32
		switch diri_os_image_slot(cstring(raw_data(e.png[:])), &w, &h, &u0, &v0, &u1, &v1) {
		case 1:
			e.uv = {u0, v0, u1, v1}
			e.state = .Ready
			return e.uv, true
		case -1:
			e.state = .None
		}
	}
	return
}

// Draws the project's icon in a rounded square of side `size` centred on (cx, cy); false when it has
// none (yet), so the caller draws its letter tile.
// A style the person picked (project_style.odin) wins over the detected icon; `label` feeds its letter.
draw_project_icon :: proc(dl: ^Draw_List, root: string, cx, cy, size: f32, th: ^Theme, alpha: f32 = 1.0, resolve := true, label := "") -> bool {
	if len(root) > 0 {
		lbl := label
		if len(lbl) == 0 do lbl = pi_base(strings.trim_right(root, "/"))
		if project_style_draw(dl, project_style_effective(&g_app, root), lbl, cx, cy, size, th, alpha) do return true
	}
	return draw_project_icon_auto(dl, root, cx, cy, size, th, alpha, resolve)
}

// The detected icon only (favicon / app icon), ignoring any picked style.
draw_project_icon_auto :: proc(dl: ^Draw_List, root: string, cx, cy, size: f32, th: ^Theme, alpha: f32 = 1.0, resolve := true) -> bool {
	uv, ok := project_icon_uv(root, resolve)
	if !ok do return false
	r := Rect{cx - size * 0.5, cy - size * 0.5, size, size}
	edge := th.text
	edge[3] = (th.dark ? 0.10 : 0.08) * alpha
	draw_image_rect(dl, r, uv[0], uv[1], uv[2], uv[3], size * 0.28, edge, 0.5, alpha)
	return true
}

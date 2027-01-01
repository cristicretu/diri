package diri

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

// The pictures, videos and audio of a step: a screenshot it read, a tool's picture, a file a command made.
//
// An agent writes `shot.png` again and again. So when a step ends, the service keeps a copy of the file
// as it is then, in `<data_dir>/tool-images`, and the step names the copy: every step shows what it
// made, also after the file changed or was deleted. On a Mac a copy takes no room until the file changes.
//
// A page of the turn shows pictures and videos at its right edge, as tall as the page, and audio under what
// the step said (turn_pages.odin).

STEP_MEDIA_KEEP_MAX  :: i64(512 << 20) // a file larger than this isn't copied: the step names the file itself
STEP_MEDIA_COPY_MAX  :: i64(64 << 20)  // the same, where a copy means writing all of it
STEP_MEDIA_TOTAL_MAX :: i64(2 << 30)   // all copies together; the oldest go first
STEP_MEDIA_NAMES     :: 64             // how many names in a command and its output are looked at
STEP_MEDIA_PREFIX    :: "tm-"

// ── Keeping them, in the service ─────────────────────────────────────────────

@(private = "file")
step_media_dir :: proc() -> string {
	if len(g_tool_details_dir_override) > 0 do return fmt.tprintf("%s/images", g_tool_details_dir_override)
	return fmt.tprintf("%s/tool-images", diri_data_dir(context.temp_allocator))
}

// A snapshot can be a flat tm-…-name.png or a tm-… folder holding the file under
// its original name. Tool results without a name are still flat ti-… files.
@(private = "file")
step_media_folder :: proc(name: string) -> bool {
	if len(name) != len(STEP_MEDIA_PREFIX) + 16 || !strings.has_prefix(name, STEP_MEDIA_PREFIX) do return false
	for c in name[len(STEP_MEDIA_PREFIX):] do if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	return true
}

@(private = "file")
step_media_entry :: proc(path: string) -> string {
	dir := path_own(step_media_dir())
	p := path_own(path)
	if len(p) <= len(dir) + 1 || p[len(dir)] != '/' || !strings.has_prefix(p, dir) do return ""
	entry := p[len(dir) + 1:]
	if slash := strings.index_byte(entry, '/'); slash >= 0 {
		if !step_media_folder(entry[:slash]) || strings.contains(entry[slash + 1:], "/") do return ""
		return entry[:slash]
	}
	return entry
}

step_media_is_kept :: proc(path: string) -> bool {
	entry := step_media_entry(path)
	return strings.has_prefix(entry, STEP_MEDIA_PREFIX) || strings.has_prefix(entry, "ti-")
}

@(private = "file")
step_media_is :: proc(path: string) -> bool {return attachment_is_image(path) || attachment_is_video(path) || audio_is(path)}

when ODIN_OS == .Darwin {
	foreign import step_media_libc "system:System"
	foreign step_media_libc {
		clonefile :: proc(src, dst: cstring, flags: u32) -> i32 ---
	}
}

@(private = "file")
step_media_copy :: proc(src, dst: string, size: i64) -> bool {
	when ODIN_OS == .Darwin {
		if clonefile(strings.clone_to_cstring(src, context.temp_allocator), strings.clone_to_cstring(dst, context.temp_allocator), 0) == 0 do return true
	}
	if size > STEP_MEDIA_COPY_MAX do return false
	part := strings.concatenate({dst, ".part"}, context.temp_allocator)
	if os.copy_file(part, src) != nil || os.rename(part, dst) != nil {
		_ = os.remove(part)
		return false
	}
	return true
}

// The copy of `path` as it is now, or `path` when there can't be one. The same file, unchanged, has one copy.
step_media_keep_file :: proc(path: string, allocator := context.temp_allocator) -> string {
	if step_media_is_kept(path) do return strings.clone(path, allocator)
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size <= 0 || fi.size > STEP_MEDIA_KEEP_MAX do return strings.clone(path, allocator)
	dir := step_media_dir()
	if !os.exists(dir) do _ = os.make_directory(dir)
	id := fmt.tprintf("%s\x00%d\x00%d", path, time.to_unix_nanoseconds(fi.modification_time), fi.size)
	key := fmt.tprintf("%s/%s%016x", dir, STEP_MEDIA_PREFIX, hash.fnv64a(transmute([]u8)id))
	dst: string
	when ODIN_OS == .Darwin {
		// Dragging a file URL gives Finder its last component, including case, spaces and Unicode.
		if os.make_directory(key) != nil {
			if old, e := os.lstat(key, context.temp_allocator); e != nil || old.type != .Directory do return strings.clone(path, allocator)
		}
		dst = fmt.aprintf("%s/%s", key, filepath.base(path), allocator = allocator)
	} else {
		base := att_base_name(path)
		dot := strings.last_index_byte(base, '.')
		name := make([dynamic]u8, 0, 48, context.temp_allocator)
		for ch in transmute([]u8)base[:max(0, dot)] {
			if len(name) >= 40 do break
			switch ch {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_': append(&name, ch)
			}
		}
		dst = fmt.aprintf("%s-%s%s", key, string(name[:]), strings.to_lower(base[dot:], context.temp_allocator), allocator = allocator)
	}
	if os.exists(dst) do return dst
	if !step_media_copy(path, dst, fi.size) {
		when ODIN_OS == .Darwin do _ = os.remove(key) // only if empty
		return strings.clone(path, allocator)
	}
	@(static) kept: int
	if kept % 64 == 0 do step_media_trim(dir, STEP_MEDIA_TOTAL_MAX)
	kept += 1
	return dst
}

// Removes the oldest copies until the rest fit in `max_bytes`.
step_media_trim :: proc(dir: string, max_bytes: i64) {
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	ours := make([dynamic]os.File_Info, 0, len(infos), context.temp_allocator)
	total: i64
	for entry in infos {
		if !strings.has_prefix(entry.name, STEP_MEDIA_PREFIX) do continue
		fi := entry
		if entry.type == .Directory && step_media_folder(entry.name) {
			// Finder may have left a .DS_Store beside the file. The folder counts, and goes, as one.
			files, e := os.read_all_directory_by_path(entry.fullpath, context.temp_allocator)
			if e != nil do continue
			fi.size = 0
			for f in files {
				fi.size += f.size
				if step_media_is(f.name) do fi.modification_time = f.modification_time
			}
		} else if fi.type != .Regular do continue
		append(&ours, fi)
		total += fi.size
	}
	if total <= max_bytes do return
	slice.sort_by(ours[:], proc(a, b: os.File_Info) -> bool {return time.diff(a.modification_time, b.modification_time) > 0})
	for fi in ours {
		if total <= max_bytes do return
		if (fi.type == .Directory ? os.remove_all(fi.fullpath) : os.remove(fi.fullpath)) == nil do total -= fi.size
	}
}

@(private = "file")
STEP_MEDIA_EXTS := [?]string{"png", "jpg", "jpeg", "webp", "gif", "bmp", "heic", "mp4", "mov", "m4v", "webm", "mkv", "wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf", "ogg", "oga", "opus"}

@(private = "file")
step_media_ext_at :: proc(s: string, dot: int) -> int {
	rest := s[dot + 1:]
	n := 0
	for n < len(rest) && n < 5 && (rest[n] >= 'a' && rest[n] <= 'z' || rest[n] >= 'A' && rest[n] <= 'Z' || rest[n] >= '0' && rest[n] <= '9') do n += 1
	for e in STEP_MEDIA_EXTS do if len(e) == n && strings.equal_fold(rest[:n], e) do return dot + 1 + n
	return -1
}

// Every name of a picture, a video or audio in `text`, as written. One with spaces only counts inside quotes.
step_media_names :: proc(text: string, out: ^[dynamic]string) {
	for i := 0; i < len(text) && len(out) < STEP_MEDIA_NAMES; i += 1 {
		if text[i] != '.' do continue
		end := step_media_ext_at(text, i)
		if end < 0 || end < len(text) && (text[end] == '_' || text[end] == '-' || text[end] == '/' || text[end] == '.' && end + 1 < len(text) && text[end + 1] > ' ' && text[end + 1] != '"' && text[end + 1] != '\'') do continue
		if end < len(text) && (text[end] == '"' || text[end] == '\'' || text[end] == '`') {
			line := strings.last_index_byte(text[:i], '\n') + 1
			if q := strings.last_index_byte(text[line:i], text[end]); q >= 0 && strings.index_byte(text[line + q + 1:end], ' ') > 0 do append(out, text[line + q + 1:end])
		}
		at := i
		walk: for at > 0 {
			switch text[at - 1] {
			case ' ', '\t', '\n', '\r', '"', '\'', '`', '=', '(', ')', '[', ']', '<', '>', '{', '}', '|', ';', ',': break walk
			case ':':
				drive := at >= 2 && at < len(text) && (text[at] == '\\' || text[at] == '/') && (at == 2 || text[at - 3] == ' ' || text[at - 3] == '"' || text[at - 3] == '\'' || text[at - 3] == '\n') && !strings.has_prefix(text[at:], "//")
				if !drive do break walk
			}
			at -= 1
		}
		if at < i do append(out, text[at:end])
		i = end - 1
	}
}

// The folders a command goes to, `cd website && …`: what it names next is in there.
@(private = "file")
step_media_cds :: proc(cmd, cwd: string) -> []string {
	dirs := make([dynamic]string, 0, 4, context.temp_allocator)
	at := cwd
	rest := cmd
	for len(dirs) < 4 {
		i := strings.index(rest, "cd ")
		if i < 0 do break
		starts := i == 0 || strings.index_byte(" \t\n;&(", rest[i - 1]) >= 0
		rest = strings.trim_left(rest[i + 3:], " ")
		if !starts || len(rest) == 0 do continue
		end := 0
		dir: string
		if rest[0] == '"' || rest[0] == '\'' {
			end = strings.index_byte(rest[1:], rest[0]) + 1
			dir = rest[1:max(1, end)]
		} else {
			end = strings.index_any(rest, " \t\n;&|)")
			if end < 0 do end = len(rest)
			dir = rest[:end]
		}
		rest = rest[end:]
		at = step_media_abs(dir, at)
		if len(at) > 0 do append(&dirs, at)
	}
	append(&dirs, cwd)
	return dirs[:]
}

@(private = "file")
step_media_abs :: proc(p, dir: string) -> string {
	p := path_own(p)
	if strings.has_prefix(p, "~/") do return strings.concatenate({os.get_env("HOME", context.temp_allocator), p[1:]}, context.temp_allocator)
	if path_abs(p) do return p
	for strings.has_prefix(p, "./") do p = p[2:]
	if len(p) == 0 || len(dir) == 0 do return dir
	return strings.concatenate({strings.trim_right(path_own(dir), "/"), "/", p}, context.temp_allocator)
}

// The pictures, videos and audio a command named and wrote while it ran.
step_media_made :: proc(d: ^Tool_Detail, cwd: string) -> []string {
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	if d.started_ms <= 0 do return out[:]
	names := make([dynamic]string, 0, 8, context.temp_allocator)
	step_media_names(d.command, &names)
	step_media_names(d.output, &names)
	if len(names) == 0 do return out[:]
	dirs := step_media_cds(d.command, cwd)
	next: for n in names {
		for dir in dirs {
			abs := step_media_abs(n, dir)
			fi, err := os.stat(abs, context.temp_allocator)
			if err != nil || fi.type != .Regular || fi.size <= 0 do continue
			at := time.to_unix_nanoseconds(fi.modification_time) / 1_000_000
			if at + 100 < d.started_ms || d.duration_ms > 0 && at > d.started_ms + d.duration_ms + 2000 do continue
			if !slice.contains(out[:], abs) do append(&out, abs)
			if len(out) >= TOOL_DETAIL_MAX_IMAGES do return out[:]
			continue next
		}
	}
	return out[:]
}

// A step ended: what it shows is kept as it is now. `local`: its files are on this computer. True: the
// step's pictures changed.
step_media_keep :: proc(thread_id, cwd: string, local: bool, msg_idx, step_idx: int) -> bool {
	d, ok := tool_detail_get(thread_id, msg_idx, step_idx)
	if !ok || !local || d.status != .Done && d.status != .Failed do return false
	#partial switch d.kind {
	case .Thinking, .Narration, .Edit, .Search, .Web: return false
	}
	for p in d.images do if strings.has_prefix(step_media_entry(p), STEP_MEDIA_PREFIX) do return false // done before
	now := make([dynamic]string, 0, TOOL_DETAIL_MAX_IMAGES, context.temp_allocator)
	file := len(d.file_path) > 0 && step_media_is(d.file_path) ? step_media_abs(d.file_path, cwd) : ""
	if d.status == .Done && len(file) > 0 && os.is_file(file) {
		append(&now, step_media_keep_file(file)) // whole, where an agent's own copy of a large one is scaled down
	} else {
		for p in d.images do append(&now, step_media_keep_file(step_media_abs(p, cwd)))
	}
	if d.kind != .Read {
		shown := len(now) > 0
		for p in step_media_made(&d, cwd) {
			if len(now) >= TOOL_DETAIL_MAX_IMAGES do break
			if shown && attachment_is_image(p) do continue // the tool gave the picture and the file it saved it to
			append(&now, step_media_keep_file(p))
		}
	}
	if len(now) == 0 || slice.equal(now[:], d.images[:]) do return false
	tool_detail_upsert(thread_id, {msg_idx = msg_idx, step_idx = step_idx, images = now})
	return true
}

// Before the app is told about a step.
step_media_on_detail :: proc(d: ^Daemon, thread_id: string, det: Tool_Detail) -> (merged: Tool_Detail, changed: bool) {
	if det.status != .Done && det.status != .Failed do return
	ti := store_find_thread(&d.state, thread_id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if !step_media_keep(thread_id, th.cwd, len(th.host) == 0, det.msg_idx, det.step_idx) do return
	return tool_detail_get(thread_id, det.msg_idx, det.step_idx)
}

// ── Which ones a step shows ──────────────────────────────────────────────────

// Chats from before copies were kept name a picture that was read twice: the file, and what the agent saw.
step_media_shown :: proc(d: Tool_Detail) -> []string {
	// From before audio was kept: the file itself.
	if len(d.images) == 0 && d.kind == .Read && d.status == .Done && audio_is(d.file_path) && path_abs(d.file_path) {
		one := make([]string, 1, context.temp_allocator)
		one[0] = d.file_path
		return one
	}
	if len(d.images) < 2 || len(d.file_path) == 0 || d.images[0] != d.file_path || !step_media_is_kept(d.images[1]) do return d.images[:]
	return d.images[1:]
}

// What a tool says in place of a picture or audio it read: "Showing binary file of type audio/wav". The
// page shows the file itself.
step_media_is_note :: proc(output: string) -> bool {
	if !strings.contains(output, "Showing binary file of type ") do return false
	rest := output
	for ln in strings.split_lines_iterator(&rest) do if s := strings.trim_space(ln); len(s) > 0 && !strings.has_prefix(s, "Showing ") do return false
	return true
}

// All of the reply that has `path`, in order: what ← and → go through in the large view.
step_media_of_reply :: proc(live: ^Store_Thread, path: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	for &m, mi in live.messages {
		if m.from_user || len(m.steps) == 0 do continue
		clear(&out)
		here := false
		for b in tool_detail_briefs(live.id, mi, len(m.steps), allocator) do for p in b.media {
			here ||= p == path
			append(&out, p)
		}
		if here do return out[:]
	}
	clear(&out)
	return out[:]
}

// ── Their size ───────────────────────────────────────────────────────────────

@(private = "file")
Step_Media_Size :: struct {
	key:   u64,
	w, h:  f32,
	known: bool, // read from the file, or loaded
}

@(private = "file")
sizes: [256]Step_Media_Size

// Read from the file's first bytes, so a page has its width before the picture has loaded.
step_media_size :: proc(path: string) -> (w, h: f32, known: bool) {
	key := text_hash(path) | 1
	s := &sizes[key % len(sizes)]
	if s.key != key {
		s^ = {key = key}
		if !attachment_is_video(path) do if iw, ih, ok := step_media_head_size(path); ok do s.w, s.h, s.known = iw, ih, true
	}
	if !s.known {
		iw, ih, u0, v0, u1, v1: f32
		if diri_os_image_slot(strings.clone_to_cstring(path, context.temp_allocator), &iw, &ih, &u0, &v0, &u1, &v1) == 1 && iw > 0 && ih > 0 do s.w, s.h, s.known = iw, ih, true
	}
	if !s.known do return 16, 9, false
	return s.w, s.h, true
}

@(private = "file")
step_media_head_size :: proc(path: string) -> (w, h: f32, ok: bool) {
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	buf := make([]u8, 256 * 1024, context.temp_allocator)
	n, _ := os.read(f, buf)
	return image_head_size(buf[:max(0, n)])
}

// Width and height out of the start of a PNG, GIF or JPEG.
image_head_size :: proc(b: []u8) -> (w, h: f32, ok: bool) {
	be16 :: proc(b: []u8) -> int {return int(b[0]) << 8 | int(b[1])}
	if len(b) >= 24 && string(b[:8]) == "\x89PNG\r\n\x1a\n" {
		w, h = f32(be16(b[16:]) << 16 | be16(b[18:])), f32(be16(b[20:]) << 16 | be16(b[22:]))
	} else if len(b) >= 10 && string(b[:4]) == "GIF8" {
		w, h = f32(int(b[6]) | int(b[7]) << 8), f32(int(b[8]) | int(b[9]) << 8)
	} else if len(b) >= 4 && b[0] == 0xFF && b[1] == 0xD8 {
		turned := false
		for i := 2; i + 9 < len(b); {
			if b[i] != 0xFF do return
			m := b[i + 1]
			if m == 0xFF {
				i += 1
				continue
			}
			size := be16(b[i + 2:])
			if m == 0xE1 && size > 8 && i + 2 + size <= len(b) do turned = jpeg_is_turned(b[i + 4:i + 2 + size])
			if m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC {
				h, w = f32(be16(b[i + 5:])), f32(be16(b[i + 7:]))
				if turned do w, h = h, w
				break
			}
			if size < 2 do return
			i += 2 + size
		}
	}
	return w, h, w > 0 && h > 0
}

// A photo taken with the phone upright is stored on its side and says so.
@(private = "file")
jpeg_is_turned :: proc(b: []u8) -> bool {
	if len(b) < 20 || string(b[:4]) != "Exif" do return false
	t := b[6:]
	le := t[0] == 'I'
	u16_at :: proc(t: []u8, i: int, le: bool) -> int {
		if i < 0 || i + 1 >= len(t) do return 0
		return le ? int(t[i]) | int(t[i + 1]) << 8 : int(t[i]) << 8 | int(t[i + 1])
	}
	at := le ? u16_at(t, 4, le) | u16_at(t, 6, le) << 16 : u16_at(t, 4, le) << 16 | u16_at(t, 6, le)
	for k in 0 ..< min(64, u16_at(t, at, le)) {
		e := at + 2 + k * 12
		if u16_at(t, e, le) == 0x0112 do return u16_at(t, e + 8, le) >= 5
	}
	return false
}

// ── Beside the words ─────────────────────────────────────────────────────────

STEP_STRIP_MAX   :: 8
STEP_STRIP_SHARE :: f32(0.56) // of the page, at most
STEP_ICON_W      :: f32(160)  // a picture smaller than this is shown at its own size

Step_Strip :: struct {
	n:    int, // how many are drawn
	w:    [STEP_STRIP_MAX]f32,
	used: f32,
	h:    f32,
	more: int, // not drawn: counted on the last one
}

@(private = "file")
step_media_aspect :: proc(path: string) -> (a: f32, icon: bool) {
	w, h, known := step_media_size(path)
	if known && w < STEP_ICON_W && h < STEP_ICON_W do return 1, true
	return clamp(w / h, 0.5, 3.4), false
}

// Every picture as wide as it is at the page's height, together at most a share of its width. One alone
// grows with a page that was opened. `min_h`: the height their width goes by while the page is shorter.
step_strip :: proc(media: []string, page_w, page_h, min_h: f32) -> (s: Step_Strip) {
	if len(media) == 0 do return
	top := page_w * STEP_STRIP_SHARE
	if len(media) == 1 {
		a, icon := step_media_aspect(media[0])
		if icon {
			s.w[0], s.h = min(top, min_h), page_h
		} else {
			s.w[0] = min(top, max(min_h, page_h) * a)
			s.h = min(page_h, max(min_h, s.w[0] / a))
		}
		s.n, s.used = 1, s.w[0]
		return
	}
	s.h = min(page_h, min_h)
	all: f32
	for p in media {
		a, _ := step_media_aspect(p)
		all += a * min_h
	}
	for p in media {
		a, _ := step_media_aspect(p)
		w := a * min_h
		if all > top do w = min(w, max(min_h * 0.6, top / f32(len(media))))
		if s.n == STEP_STRIP_MAX || s.n > 0 && s.used + w > top + 1 do break
		s.w[s.n] = w
		s.n += 1
		s.used += w
	}
	s.more = len(media) - s.n
	return
}

// The part of the picture that fills `r`: its middle, and the top of a tall one.
@(private = "file")
step_media_crop :: proc(r: Rect, w, h: f32) -> (u0, v0, u1, v1: f32) {
	u0, v0, u1, v1 = zoom_crop_for(r, w, h)
	return u0, 0, u1, v1 - v0
}

// One picture in `r`. `rt`, `rb`: how round its right corners are.
@(private = "file")
step_media_draw_one :: proc(dl: ^Draw_List, path: string, r: Rect, rt, rb: f32, key: u64, th: ^Theme) {
	vid := attachment_is_video(path)
	old := dl.clip
	defer dl.clip = old
	clip_push(dl, r)
	// Round only at the right: the rest of the shape lies outside.
	rad := max(rt, rb)
	full := Rect{r.x - rad, r.y - (rt > 0 ? 0 : rad), r.w + rad, r.h + (rt > 0 ? 0 : rad) + (rb > 0 ? 0 : rad)}
	bed := mix_rgb(surface_color(th, 2), th.text, 0.05, 1)
	draw_rect(dl, full, bed, rad)
	if zoom_thumb(dl, r, path, key, true, rad, is_video = vid, top = true) do return
	iw, ih, u0, v0, u1, v1: f32
	st := diri_os_image_slot(strings.clone_to_cstring(path, context.temp_allocator), &iw, &ih, &u0, &v0, &u1, &v1)
	if st == 1 {
		media_gif_step(path)
		if !vid && iw < STEP_ICON_W && ih < STEP_ICON_W {
			k := min(1, min((r.w - 8) / iw, (r.h - 8) / ih))
			w, h := iw * k, ih * k
			draw_image_rect(dl, Rect{r.x + (r.w - w) * 0.5, r.y + (r.h - h) * 0.5, w, h}, u0, v0, u1, v1, 0)
		} else {
			c0, d0, c1, d1 := step_media_crop(r, iw, ih)
			// The same scale carried on to the rounded shape's own edges.
			pu, pv := (c1 - c0) / max(1, r.w), (d1 - d0) / max(1, r.h)
			c0 -= (r.x - full.x) * pu
			d0 -= (r.y - full.y) * pv
			d1 += (full.y + full.h - r.y - r.h) * pv
			du, dv := u1 - u0, v1 - v0
			draw_image_rect(dl, full, u0 + c0 * du, v0 + d0 * dv, u0 + c1 * du, v0 + d1 * dv, rad)
		}
	} else if st < 0 && !vid {
		draw_ui_icon(dl, .File_06, r.x + r.w * 0.5, r.y + r.h * 0.5, min(16, r.h * 0.6), th.text_muted)
	}
	if vid {
		zoom_draw_play_badge(dl, r, r.h < 60)
		if r.h > 90 do video_draw_length(dl, r, path)
	}
}

// At the right of `page`, edge to edge. `under`: something is above it, so only its lower corner is round.
step_strip_draw :: proc(dl: ^Draw_List, media: []string, s: ^Step_Strip, page: Rect, radius: f32, under: bool, key: u64, th: ^Theme) {
	x := page.x + page.w - s.used
	for i in 0 ..< s.n {
		last := i == s.n - 1
		r := Rect{x, page.y, s.w[i], s.h}
		whole := s.h > page.h - 1
		step_media_draw_one(dl, media[i], r, last && !under ? radius : 0, last && whole ? radius : 0, key | u64(i), th)
		if last && s.more > 0 {
			old := clip_push(dl, r)
			rad := whole || !under ? radius : 0
			draw_rect(dl, Rect{r.x - rad, r.y - (under ? rad : 0), r.w + rad, r.h + (under ? rad : 0) + (whole ? 0 : rad)}, Color{0, 0, 0, 0.58}, rad)
			dl.clip = old
			draw_text_center(dl, fmt.tprintf("+%d", s.more), r, 14, Color{1, 1, 1, 0.96})
		}
		if i == 0 do draw_rect(dl, Rect{r.x, r.y, 1, r.h}, th.border)
		else do draw_rect(dl, Rect{r.x - 0.5, r.y, 1.5, r.h}, th.dark ? surface_color(th, 2) : Color{0, 0, 0, 0.2}) // two white pages are two pictures
		if !whole do draw_rect(dl, Rect{r.x, r.y + r.h, r.w, 1}, th.border)
		x += s.w[i]
	}
}

STEP_THUMB_H   :: f32(19)
STEP_THUMB_MAX :: 5

// Small ones at the end of a row. How much room they take.
step_thumbs_draw :: proc(dl: ^Draw_List, media: []string, row: Rect, key: u64, th: ^Theme) -> f32 {
	n := min(len(media), STEP_THUMB_MAX)
	right := row.x + row.w
	x := right
	for i := n - 1; i >= 0; i -= 1 {
		audio := audio_is(media[i])
		w := AUD_CHIP_W
		if !audio {
			a, _ := step_media_aspect(media[i])
			w = clamp(STEP_THUMB_H * a, 12, 34)
		}
		x -= w
		r := Rect{x, row.y + (row.h - STEP_THUMB_H) * 0.5, w, STEP_THUMB_H}
		if audio {
			draw_rect(dl, r, mix_rgb(surface_color(th, 2), th.text, 0.05, 1), 4, th.border, 1)
			if !audio_tile_draw(dl, r, r, media[i], 4, th.text_secondary, th) do draw_ui_icon(dl, .Volume_Max, r.x + r.w * 0.5, r.y + r.h * 0.5, 11, th.text_muted)
			x -= 4
			continue
		}
		vid := attachment_is_video(media[i])
		draw_rect(dl, r, mix_rgb(surface_color(th, 2), th.text, 0.05, 1), 4)
		if !zoom_thumb(dl, r, media[i], key | u64(i), true, 4, is_video = vid, top = true) {
			iw, ih, u0, v0, u1, v1: f32
			if diri_os_image_slot(strings.clone_to_cstring(media[i], context.temp_allocator), &iw, &ih, &u0, &v0, &u1, &v1) == 1 {
				c0, d0, c1, d1 := step_media_crop(r, iw, ih)
				du, dv := u1 - u0, v1 - v0
				draw_image_rect(dl, r, u0 + c0 * du, v0 + d0 * dv, u0 + c1 * du, v0 + d1 * dv, 4)
			}
			if vid do zoom_draw_play_badge(dl, r, true)
		}
		draw_rect(dl, r, Color{0, 0, 0, 0}, 4, th.border, 1)
		x -= 4
	}
	return n > 0 ? right - x + 4 : 0
}

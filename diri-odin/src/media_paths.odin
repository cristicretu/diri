package diri

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Where a picture or video named in a reply is: `![After](shots/after.png)`. Agents write these the way
// they write any path: from the folder they work in, with ~, as file://, or with %20 for spaces. The
// loader takes only a whole path or a web address.

// The chat being laid out, set around it (chat_stream.odin, main.odin, chat_anchor.odin).
Media_Chat :: struct {
	cwds: [2]string, // tried in order: the folder its work is in, then the one it was started in
	vp:   Rect, // where its videos take clicks; empty while measuring, and outside a chat
	pane: u64, // one chat in two panes keeps its videos apart
}

@(thread_local)
g_media: Media_Chat

media_chat :: proc(live: ^Store_Thread, vp: Rect = {}, pane: u64 = 0) -> (c: Media_Chat) {
	c = {vp = vp, pane = pane}
	if live == nil do return
	c.cwds[1] = live.cwd
	if r := prt_find(live.id); r != nil do c.cwds[0] = prt_str(r.wt_buf[:], r.wt_len)
	return
}

media_is_web :: proc(url: string) -> bool {
	return strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://")
}

media_is_video :: proc(url: string) -> bool {
	if !media_is_web(url) do return att_is_video_path(url)
	if end := strings.index_any(url, "?#"); end >= 0 do return att_is_video_path(url[:end])
	return att_is_video_path(url)
}

MEDIA_FOUND_N :: 128
MEDIA_LOOK_AGAIN :: time.Second // a file named before it was written

@(private = "file")
Media_Found :: struct {
	key:  u64,
	path: string, // "" = not there
	at:   time.Tick,
}

@(private = "file", thread_local)
g_media_found: [MEDIA_FOUND_N]Media_Found

// The whole path of `url`, or the address itself for a web one. False: no such file.
// Asked for on every frame a picture is drawn, so what was found is kept.
media_path :: proc(url: string) -> (path: string, ok: bool) {
	if len(url) == 0 do return
	if media_is_web(url) do return url, true
	key := (text_hash(url) ~ text_hash(g_media.cwds[0]) * 0x9E3779B97F4A7C15 ~ text_hash(g_media.cwds[1]) * 0xC2B2AE3D27D4EB4F) | 1
	e := &g_media_found[key % MEDIA_FOUND_N]
	if e.key != key || (len(e.path) == 0 && time.tick_since(e.at) > MEDIA_LOOK_AGAIN) {
		delete(e.path, runtime.heap_allocator())
		e^ = {key = key, path = strings.clone(media_find(url, g_media.cwds[:]), runtime.heap_allocator()), at = time.tick_now()}
	}
	return e.path, len(e.path) > 0
}

@(private = "file")
media_find :: proc(url: string, cwds: []string) -> string {
	there :: proc(p: string, cwds: []string) -> string {
		p := path_own(p)
		if strings.has_prefix(p, "~/") do p = strings.concatenate({os.get_env("HOME", context.temp_allocator), p[1:]}, context.temp_allocator)
		if path_abs(p) do return os.is_file(p) ? p : ""
		for strings.has_prefix(p, "./") do p = p[2:]
		for cwd in cwds {
			if len(cwd) == 0 || len(p) == 0 do continue
			abs := strings.concatenate({strings.trim_right(path_own(cwd), "/"), "/", p}, context.temp_allocator)
			if os.is_file(abs) do return abs
		}
		return ""
	}
	p := strings.trim_prefix(strings.trim_prefix(url, FILE_LINK_SCHEME), "file://")
	if found := there(p, cwds); len(found) > 0 do return found
	if dec, ok := phone_percent_decode(p, false); ok && dec != p do return there(dec, cwds)
	return ""
}

// The picture that starts `s`: `![alt](path)`, `![alt](<path>)` or `![alt](path "title")`. A path may
// have spaces, as a Mac's screen recordings do, and brackets. `end`: the byte after it.
media_md_at :: proc(s: string) -> (alt, url: string, end: int, ok: bool) {
	if !strings.has_prefix(s, "![") do return
	mid := strings.index(s, "](")
	if mid < 2 do return
	from := mid + 2
	depth := 0
	close := -1
	angle := from < len(s) && s[from] == '<'
	for i in from ..< len(s) {
		c := s[i]
		if angle {
			if c == '>' do angle = false
			continue
		}
		if c == '(' do depth += 1
		if c != ')' do continue
		if depth == 0 {
			close = i
			break
		}
		depth -= 1
	}
	if close < 0 do return
	dest := strings.trim_space(s[from:close])
	if strings.has_prefix(dest, "<") {
		dest = dest[1:max(1, strings.index_byte(dest, '>'))]
	} else if len(dest) > 2 && (dest[len(dest) - 1] == '"' || dest[len(dest) - 1] == '\'') {
		q := [2]u8{' ', dest[len(dest) - 1]}
		if t := strings.index(dest, string(q[:])); t > 0 do dest = strings.trim_space(dest[:t])
	}
	return strings.trim_space(s[2:mid]), dest, close + 1, len(dest) > 0
}

// A GIF in the chat plays while it is in view. Asks for the next frame when it is due.
media_gif_step :: proc(path: string) {
	if !strings.has_suffix(path, ".gif") || media_is_web(path) do return
	when !ODIN_TEST {if diri_os_reduce_motion() do return}
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	delays: [WN_MAX_FRAMES]f32
	n := int(diri_os_image_frames(cp, raw_data(delays[:]), WN_MAX_FRAMES))
	if n < 2 do return
	idx, wait := wn_frame_at(delays[:min(n, WN_MAX_FRAMES)], f32(g_app.elapsed_sec) * 1000)
	_ = diri_os_image_show_frame(cp, i32(idx))
	diri_os_request_render_after(f64(max(wait, 8)))
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_media_md_at :: proc(t: ^testing.T) {
	Case :: struct {
		s, alt, url: string,
		end:         int,
	}
	for c in ([]Case{
		{"![After](a.png)", "After", "a.png", 15},
		{"![](a.png) ![b](c.png)", "", "a.png", 10},
		{`![a](a.png "The title")`, "a", "a.png", 23},
		{"![a](</tmp/my shot.png>)", "a", "/tmp/my shot.png", 24},
		{"![a](/tmp/Screen Recording 2026-12-22 at 10.02.31.mov)", "a", "/tmp/Screen Recording 2026-12-22 at 10.02.31.mov", 54},
		{"![a](/tmp/shot (2).png)", "a", "/tmp/shot (2).png", 23},
	}) {
		alt, url, end, ok := media_md_at(c.s)
		testing.expectf(t, ok && alt == c.alt && url == c.url && end == c.end, "%s: %q %q %d", c.s, alt, url, end)
	}
	for s in ([]string{"![a](", "![a]()", "![a] (b.png)", "[a](b.png)", "![a](b.png"}) {
		_, _, _, ok := media_md_at(s)
		testing.expectf(t, !ok, "%s is no picture", s)
	}
	testing.expect(t, media_is_video("/a/b.MOV") && media_is_video("https://x.dev/a.mp4?token=1.png") && !media_is_video("https://x.dev/a.png?v=a.mp4"))
}

@(test)
test_media_path_finds_what_an_agent_wrote :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "diri-media-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	in_dir :: proc(dir, p: string) -> string {return strings.concatenate({dir, "/", p}, context.temp_allocator)}
	_ = os.make_directory_all(in_dir(dir, "wt/shots"))
	_ = os.make_directory_all(in_dir(dir, "main"))
	for f in ([]string{"wt/shots/after 1.png", "main/old.png", "wt/100%.png"}) do _ = os.write_entire_file(in_dir(dir, f), []u8{1})
	saved := g_media
	defer g_media = saved
	g_media = {cwds = {in_dir(dir, "wt"), in_dir(dir, "main")}}
	Case :: struct {
		url, want: string,
	}
	for c in ([]Case{
		{"shots/after 1.png", "wt/shots/after 1.png"},
		{"./shots/after%201.png", "wt/shots/after 1.png"},
		{"old.png", "main/old.png"}, // only where the chat was started
		{"100%.png", "wt/100%.png"},
		{in_dir(dir, "main/old.png"), "main/old.png"},
		{strings.concatenate({"file://", in_dir(dir, "wt/shots/after%201.png")}, context.temp_allocator), "wt/shots/after 1.png"},
	}) {
		got, ok := media_path(c.url)
		testing.expectf(t, ok && path_own(got) == path_own(in_dir(dir, c.want)), "%s -> %s", c.url, got)
	}
	_, ok := media_path("shots/none.png")
	testing.expect(t, !ok, "a file that isn't there")
	web, web_ok := media_path("https://x.dev/a.png")
	testing.expect(t, web_ok && web == "https://x.dev/a.png")
	for &e in g_media_found do delete(e.path, runtime.heap_allocator())
	g_media_found = {}
}

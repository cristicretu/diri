package diri

import "core:os"
import "core:testing"
import "core:time"

// ── Browser tab favicons ─────────────────────────────────────────────────────
// Per-host favicon table. The native side (browser_bridge.m) resolves a host's icon into
// ~/.diri-odin/favicons/<key>.png off the main thread; once the PNG exists it goes into the shared
// image atlas through diri_os_image_slot and is drawn as an image quad. Until then (or if the site
// has no usable icon) callers draw the globe.

when NATIVE_PLATFORM {
	foreign import favicon_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign favicon_lib {
		diri_os_favicon_request :: proc(slot: i32, key: cstring) -> i32 ---
		diri_os_favicon_poll    :: proc(req: i32) -> i32 ---
		diri_os_account_icon    :: proc(domain, at: cstring, fetch: bool) -> i32 --- // account_badge.odin
		diri_os_account_icon_make :: proc(from, to: cstring) -> bool ---
		diri_os_favicon_key     :: proc(url: cstring, out: [^]u8, cap: i32) -> i32 ---
	}
}

FAVICON_CACHE_MAX :: 32
FAVICON_KEY_CAP :: 96
FAVICON_MAX_RETRIES :: 4

Favicon_State :: enum u8 {
	Unknown,   // nothing asked yet (or waiting for the page to settle before asking it)
	Pending,   // native request in flight
	Uploading, // PNG on disk, waiting for the image atlas upload
	Ready,
	Failed,
}

Favicon_Entry :: struct {
	key:          [FAVICON_KEY_CAP]u8,
	key_len:      int,
	path:         [320]u8, // NUL-terminated cache path
	state:        Favicon_State,
	req:          i32,
	disk_checked: bool, // disk cache already missed; only a live page can fill it now
	live_tried:   bool, // a live-page fetch has been attempted
	retries:      int,
	retry_at:     f64,
	last_use:     f64,
	uv:           [4]f32,
}

Favicon_Cache :: struct {
	entries: [FAVICON_CACHE_MAX]Favicon_Entry,
	count:   int,
}

g_favicons: Favicon_Cache

// Lowercased "host[_port]" of an http(s) URL; every byte outside [a-z0-9.-] becomes '_'.
// Mirrors diri_os_favicon_key in browser_bridge.m (both must produce identical keys).
favicon_key_from_url :: proc(url: string, out: []u8) -> string {
	if len(out) == 0 do return ""
	s := url
	if len(s) >= 8 && ascii_prefix_fold(s, "https://") {
		s = s[8:]
	} else if len(s) >= 7 && ascii_prefix_fold(s, "http://") {
		s = s[7:]
	} else {
		return ""
	}
	end := 0
	for end < len(s) && s[end] != '/' && s[end] != '?' && s[end] != '#' do end += 1
	host := s[:end]
	for i := len(host) - 1; i >= 0; i -= 1 {
		if host[i] == '@' {
			host = host[i + 1:]
			break
		}
	}
	n := 0
	for i in 0 ..< len(host) {
		if n >= len(out) do break
		c := host[i]
		if c >= 'A' && c <= 'Z' do c = c - 'A' + 'a'
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-'
		out[n] = ok ? c : '_'
		n += 1
	}
	if n == 0 || out[0] == '.' do return ""
	return string(out[:n])
}

@(private = "file")
ascii_prefix_fold :: proc(s, prefix: string) -> bool {
	if len(s) < len(prefix) do return false
	for i in 0 ..< len(prefix) {
		c := s[i]
		if c >= 'A' && c <= 'Z' do c = c - 'A' + 'a'
		if c != prefix[i] do return false
	}
	return true
}

@(private = "file")
favicon_entry_for_key :: proc(fc: ^Favicon_Cache, key: string, now: f64) -> ^Favicon_Entry {
	for i in 0 ..< fc.count {
		e := &fc.entries[i]
		if string(e.key[:e.key_len]) == key do return e
	}
	idx := fc.count
	if fc.count < FAVICON_CACHE_MAX {
		fc.count += 1
	} else {
		// Evict the least recently drawn entry that has no native request in flight.
		idx = -1
		oldest := f64(1e30)
		for i in 0 ..< fc.count {
			e := &fc.entries[i]
			if e.state == .Pending do continue
			if e.last_use < oldest {
				oldest = e.last_use
				idx = i
			}
		}
		if idx < 0 do return nil
	}
	e := &fc.entries[idx]
	e^ = Favicon_Entry{req = -1, last_use = now}
	e.key_len = min(len(key), FAVICON_KEY_CAP)
	copy(e.key[:e.key_len], key[:e.key_len])
	home := os.get_env("HOME", context.temp_allocator)
	pb := e.path[:len(e.path) - 1]
	n := 0
	for part in ([]string{home, "/.diri-odin/favicons/", key, ".png"}) {
		c := min(len(part), len(pb) - n)
		copy(pb[n:n + c], part[:c])
		n += c
	}
	e.path[n] = 0
	return e
}

// Advances the per-host state machine for this tab and returns the favicon's atlas UVs once ready.
// Cheap enough to call from draw code: a short linear scan plus at most one native poll.
favicon_for_browser :: proc(bt: ^Browser_Tab_State, now: f64) -> (uv: [4]f32, ok: bool) {
	if bt == nil do return
	kbuf: [FAVICON_KEY_CAP]u8
	key := favicon_key_from_url(browser_tab_url(bt), kbuf[:])
	if len(key) == 0 do return
	e := favicon_entry_for_key(&g_favicons, key, now)
	if e == nil do return
	e.last_use = now
	live := bt.native_slot >= 0 && !bt.is_loading

	switch e.state {
	case .Ready:
		e.state = .Uploading // ask the atlas every time: a full atlas starts over and the icon moves
	case .Failed:
		return
	case .Unknown:
		if now < e.retry_at do return
		if e.disk_checked && !live do return
		kc: [FAVICON_KEY_CAP + 1]u8
		copy(kc[:len(key)], key)
		req := diri_os_favicon_request(live ? bt.native_slot : -1, cstring(raw_data(kc[:])))
		if req < 0 {
			e.retry_at = now + 1.0
			return
		}
		e.req = req
		e.state = .Pending
		if live do e.live_tried = true
	case .Pending:
		switch diri_os_favicon_poll(e.req) {
		case 0:
			return
		case 1:
			e.state = .Uploading
		case -2:
			e.retries += 1
			e.state = (e.retries > FAVICON_MAX_RETRIES) ? .Failed : .Unknown
			e.retry_at = now + 1.5
		case:
			e.disk_checked = true
			e.state = e.live_tried ? .Failed : .Unknown
		}
		e.req = -1
	case .Uploading:
	}
	if e.state == .Uploading {
		w, h, u0, v0, u1, v1: f32
		switch diri_os_image_slot(cstring(raw_data(e.path[:])), &w, &h, &u0, &v0, &u1, &v1) {
		case 1:
			e.uv = {u0, v0, u1, v1}
			e.state = .Ready
			return e.uv, true
		case -1:
			e.state = .Failed
		}
	}
	return
}

// Draws the tab's favicon centred on (cx, cy), or the globe until it is available.
draw_browser_favicon :: proc(dl: ^Draw_List, bt: ^Browser_Tab_State, cx, cy: f32, globe_color: Color, size_pt: f32 = 14.0) {
	if uv, ok := favicon_for_browser(bt, g_app.elapsed_sec); ok {
		s := size_pt
		draw_image_rect(dl, Rect{cx - s * 0.5, cy - s * 0.5, s, s}, uv[0], uv[1], uv[2], uv[3], 3.0)
		return
	}
	draw_browser_icon(dl, cx, cy, globe_color, size_pt)
}

// Same, for a Browser agent (sidebar row, split pill, pane header).
draw_browser_agent_icon :: proc(dl: ^Draw_List, app: ^App_State, a: ^Agent_Thread, cx, cy: f32, globe_color: Color, size_pt: f32 = 14.0) {
	bt := app != nil && a != nil ? row_browser(app, a) : nil
	draw_browser_favicon(dl, bt, cx, cy, globe_color, size_pt)
}

@(test)
test_favicon_key_from_url :: proc(t: ^testing.T) {
	b: [FAVICON_KEY_CAP]u8
	testing.expect_value(t, favicon_key_from_url("https://GitHub.com/anaralabs/anara/pull/42", b[:]), "github.com")
	testing.expect_value(t, favicon_key_from_url("http://localhost:3000/app?x=1", b[:]), "localhost_3000")
	testing.expect_value(t, favicon_key_from_url("https://user:pw@docs.anara.com#top", b[:]), "docs.anara.com")
	testing.expect_value(t, favicon_key_from_url("HTTPS://example.org", b[:]), "example.org")
	testing.expect_value(t, favicon_key_from_url("file:///tmp/index.html", b[:]), "")
	testing.expect_value(t, favicon_key_from_url("about:blank", b[:]), "")
	testing.expect_value(t, favicon_key_from_url("https://", b[:]), "")
	testing.expect_value(t, favicon_key_from_url("https://../etc", b[:]), "")
	testing.expect_value(t, favicon_key_from_url("http://[::1]:8080/", b[:]), "___1__8080")
}

@(test)
test_favicon_key_matches_native :: proc(t: ^testing.T) {
	urls := []cstring{
		"https://GitHub.com/anaralabs/anara/pull/42",
		"http://localhost:3000/app?x=1",
		"https://user:pw@docs.anara.com#top",
		"http://[::1]:8080/",
		"file:///tmp/x",
		"https://ünï.example/",
	}
	for u in urls {
		ob: [FAVICON_KEY_CAP]u8
		nb: [FAVICON_KEY_CAP]u8
		odin_key := favicon_key_from_url(string(u), ob[:])
		n := diri_os_favicon_key(u, raw_data(nb[:]), i32(len(nb)))
		testing.expect_value(t, string(nb[:n]), odin_key)
	}
}

@(test)
test_favicon_request_rejects_bad_keys_and_misses_disk :: proc(t: ^testing.T) {
	testing.expect_value(t, diri_os_favicon_request(-1, "../etc"), -1)
	testing.expect_value(t, diri_os_favicon_request(-1, ""), -1)
	testing.expect_value(t, diri_os_favicon_request(-1, "a/b"), -1)
	// Disk-only lookup for a host that can never be cached resolves to "failed" off the main thread.
	req := diri_os_favicon_request(-1, "diri-test-never-cached.invalid")
	testing.expect(t, req >= 0, "request handle")
	r: i32 = 0
	for _ in 0 ..< 400 {
		r = diri_os_favicon_poll(req)
		if r != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, r, -1)
}

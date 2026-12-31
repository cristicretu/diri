package rproto

import "core:testing"

@(test)
test_frame_roundtrip_and_split :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	write_hello(&buf, "abcdef0123456789")
	write_data(&buf, "s1abcd", 42, transmute([]u8)string("hello"))
	sp := Spawn_Req{req = 7, sid = "abcd1234", agent = "Claude", argv = {"claude", "--x"}, cwd = "/w", env = {"TERM=xterm-256color"}, cols = 80, rows = 24, flags = FLAG_RETURN_SHELL}
	write_spawn(&buf, sp)
	// Byte-at-a-time feed must yield the same three frames.
	off := 0
	got := 0
	for end := 1; end <= len(buf); end += 1 {
		typ, payload, used, st := next_frame(buf[off:end])
		if st == .Need_More do continue
		testing.expect_value(t, st, Parse.Ok)
		switch got {
		case 0:
			h, ok := read_hello(payload)
			testing.expect(t, ok)
			testing.expect_value(t, hello_compatible(h), Err.None)
			testing.expect_value(t, h.build, "abcdef0123456789")
		case 1:
			testing.expect_value(t, typ, Msg.Data)
			r := reader(payload)
			testing.expect_value(t, get_str(&r), "s1abcd")
			testing.expect_value(t, get_u64(&r), u64(42))
			testing.expect_value(t, string(get_bytes(&r)), "hello")
			testing.expect(t, r.ok && !more(&r))
		case 2:
			s2, ok := read_spawn(payload, context.temp_allocator)
			testing.expect(t, ok)
			testing.expect_value(t, s2.sid, "abcd1234")
			testing.expect_value(t, len(s2.argv), 2)
			testing.expect_value(t, s2.argv[1], "--x")
			testing.expect_value(t, s2.env[0], "TERM=xterm-256color")
			testing.expect_value(t, s2.rows, u16(24))
			testing.expect_value(t, s2.flags, FLAG_RETURN_SHELL)
		}
		got += 1
		off += used
	}
	testing.expect_value(t, got, 3)
	testing.expect_value(t, off, len(buf))
}

@(test)
test_frame_limits_and_version :: proc(t: ^testing.T) {
	big := [5]u8{0xff, 0xff, 0xff, 0x7f, 1}
	_, _, _, st := next_frame(big[:])
	testing.expect_value(t, st, Parse.Too_Big)
	zero := [5]u8{0, 0, 0, 0, 1}
	_, _, _, st = next_frame(zero[:])
	testing.expect_value(t, st, Parse.Too_Big)
	testing.expect_value(t, hello_compatible(Hello{magic = MAGIC, major = MAJOR + 1}), Err.Version)
	testing.expect_value(t, hello_compatible(Hello{magic = 1, major = MAJOR}), Err.Magic)
	testing.expect_value(t, hello_compatible(Hello{magic = MAGIC, major = MAJOR, minor = MINOR + 5}), Err.None)
	// A truncated payload never reads past the end.
	r := reader([]u8{3, 0, 0, 0, 'a'})
	_ = get_str(&r)
	testing.expect(t, !r.ok)
	testing.expect(t, valid_sid("a1b2c3d4"))
	testing.expect(t, !valid_sid("../etc"))
	testing.expect(t, !valid_sid("ABC123"))
	testing.expect(t, valid_build("0123abcdef"))
	testing.expect(t, !valid_build("0123abcdeg"))
	testing.expect(t, !valid_build("ab;rm -rf"))
}

@(test)
test_origin_key :: proc(t: ^testing.T) {
	cases := [?][2]string{
		{"git@github.com:Cristi/Diri.git", "github.com/Cristi/Diri"},
		{"https://user@GitHub.com/Cristi/Diri", "github.com/Cristi/Diri"},
		{"ssh://git@github.com:22/Cristi/Diri.git/", "github.com/Cristi/Diri"},
		{"https://github.com/Cristi/Diri.git", "github.com/Cristi/Diri"},
		{"/srv/git/diri.git", ""},
		{"", ""},
	}
	for c in cases {
		testing.expect_value(t, origin_key(c[0], context.temp_allocator), c[1])
	}
	cfg := "[core]\n\tbare = false\n[remote \"upstream\"]\n\turl = git@x.com:a/b\n[remote \"origin\"]\n\turl = git@github.com:Cristi/Diri.git\n\tfetch = +refs/heads/*\n"
	testing.expect_value(t, config_origin_url(cfg), "git@github.com:Cristi/Diri.git")
}

@(test)
test_fg_roundtrip :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	write_fg(&buf, Fg_Info{sid = "abcd1234", pid = 42, exe = "/usr/bin/vim", argv = {"vim", "README.md"}, cwd = "/home/c/diri", jobs = 2})
	typ, payload, used, st := next_frame(buf[:])
	testing.expect_value(t, st, Parse.Ok)
	testing.expect_value(t, typ, Msg.Fg)
	testing.expect_value(t, used, len(buf))
	f, ok := read_fg(payload, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, f.pid, i32(42))
	testing.expect_value(t, f.exe, "/usr/bin/vim")
	testing.expect_value(t, len(f.argv), 2)
	testing.expect_value(t, f.argv[1], "README.md")
	testing.expect_value(t, f.cwd, "/home/c/diri")
	testing.expect_value(t, f.jobs, u16(2))
	old, old_ok := read_fg(payload[:len(payload) - 2], context.temp_allocator) // a helper from before `jobs`
	testing.expect(t, old_ok && old.jobs == 0 && old.cwd == "/home/c/diri")
	_, bad := read_fg(payload[:len(payload) - 3], context.temp_allocator)
	testing.expect(t, !bad)
}

@(test)
test_stats_roundtrip :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	write_stats(&buf, Host_Stats{cores = 8, load_milli = 420, mem_total = 16 << 30, mem_avail = 9 << 30, disk_free = 120 << 30, disk_total = 400 << 30, uptime_s = 86400 * 12, sessions = 3, agents = "claude 2.1.332\ncodex 0.154.0", agents_ready = true})
	tt, payload, _, st := next_frame(buf[:])
	testing.expect_value(t, st, Parse.Ok)
	testing.expect_value(t, tt, Msg.Stats)
	h, ok := read_stats(payload)
	testing.expect(t, ok)
	testing.expect_value(t, h.cores, u16(8))
	testing.expect_value(t, h.mem_avail, u64(9 << 30))
	testing.expect_value(t, h.agents, "claude 2.1.332\ncodex 0.154.0")
	testing.expect(t, h.agents_ready)
}

@(test)
test_sync_auth_roundtrip :: proc(t: ^testing.T) {
	buf: [dynamic]u8
	defer delete(buf)
	payload_bytes := transmute([]u8)string(`{"token":"test"}`)
	write_sync_auth(&buf, Sync_Auth_Req{req = 9, provider = "gemini", slot = "gemini-1", data = payload_bytes})
	tt, payload, _, st := next_frame(buf[:])
	testing.expect_value(t, st, Parse.Ok)
	testing.expect_value(t, tt, Msg.Sync_Auth)
	sa, ok := read_sync_auth(payload)
	testing.expect(t, ok)
	testing.expect_value(t, sa.req, u32(9))
	testing.expect_value(t, sa.provider, "gemini")
	testing.expect_value(t, sa.slot, "gemini-1")
	testing.expect_value(t, string(sa.data), `{"token":"test"}`)

	// Reject bad provider and path-traversal slot.
	clear(&buf)
	write_sync_auth(&buf, Sync_Auth_Req{req = 1, provider = "unknown", slot = "ok", data = payload_bytes})
	_, p2, _, _ := next_frame(buf[:])
	_, ok2 := read_sync_auth(p2)
	testing.expect(t, !ok2)
	clear(&buf)
	write_sync_auth(&buf, Sync_Auth_Req{req = 1, provider = "claude", slot = "../bad", data = payload_bytes})
	_, p3, _, _ := next_frame(buf[:])
	_, ok3 := read_sync_auth(p3)
	testing.expect(t, !ok3)

	// Auth_Synced reply round-trip.
	clear(&buf)
	write_auth_synced(&buf, 9, true, "")
	tt4, p4, _, st4 := next_frame(buf[:])
	testing.expect_value(t, st4, Parse.Ok)
	testing.expect_value(t, tt4, Msg.Auth_Synced)
	req, okf, emsg, parsed := read_auth_synced(p4)
	testing.expect(t, parsed && okf && req == 9 && len(emsg) == 0)
}

@(test)
test_folder_listings_roundtrip_and_stop_in_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf := make([dynamic]u8, context.temp_allocator)
	at := Folder{"/srv/api", "github.com/a/api", "main"}
	write_folder_listed(&buf, "~/api", at, {"docs", "ünï"})
	typ, payload, _, st := next_frame(buf[:])
	testing.expect_value(t, st, Parse.Ok)
	testing.expect_value(t, typ, Msg.Folder_Listed)
	asked, got, names, ok := read_folder_listed(payload)
	testing.expect(t, ok && asked == "~/api" && got == at && len(names) == 2 && names[1] == "ünï")
	_, _, _, ok = read_folder_listed(payload[:len(payload) - 1])
	testing.expect(t, !ok, "a cut frame is refused")

	clear(&buf)
	write_repo_listed(&buf, {at, {path = "/b"}})
	typ, payload, _, _ = next_frame(buf[:])
	repos, rok := read_repo_listed(payload)
	testing.expect(t, typ == .Repo_Listed && rok && len(repos) == 2 && repos[0] == at && repos[1].path == "/b")

	// The longest names there are: fewer of them, never a frame the other side drops.
	long := make([]u8, 255, context.temp_allocator)
	for &b in long do b = 'x'
	many := make([]string, FOLDER_NAMES_MAX + 50, context.temp_allocator)
	for &m in many do m = string(long)
	clear(&buf)
	write_folder_listed(&buf, "/", {path = "/"}, many)
	_, payload, _, st = next_frame(buf[:])
	testing.expect_value(t, st, Parse.Ok)
	_, _, names, ok = read_folder_listed(payload)
	testing.expect(t, ok && len(names) > 1000 && len(names) < FOLDER_NAMES_MAX)
}

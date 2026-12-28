package diri

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// What a shell started by diri_pty_spawn sees for "$LC_ALL|$LC_CTYPE|$LANG", with the given
// locale variables set in Diri's own environment ("" = unset), which is restored after.
@(private = "file")
pty_locale_seen :: proc(t: ^testing.T, lc_all, lc_ctype, lang: string) -> string {
	keys := [3]string{"LC_ALL", "LC_CTYPE", "LANG"}
	want := [3]string{lc_all, lc_ctype, lang}
	saved: [3]string
	had: [3]bool
	for k, i in keys do saved[i], had[i] = os.lookup_env(k, context.temp_allocator)
	for k, i in keys {
		if len(want[i]) > 0 do os.set_env(k, want[i])
		else do os.unset_env(k)
	}
	argv := []cstring{"/bin/sh", "-c", "printf '<%s|%s|%s>' \"$LC_ALL\" \"$LC_CTYPE\" \"$LANG\"", nil}
	pid, mfd: i32 = -1, -1
	spawned := diri_pty_spawn(raw_data(argv), "", 80, 24, &pid, &mfd)
	for k, i in keys {
		if had[i] do os.set_env(k, saved[i])
		else do os.unset_env(k)
	}
	if !testing.expect_value(t, spawned, 0) do return ""
	defer diri_fd_close(mfd)
	out := strings.builder_make(context.temp_allocator)
	buf: [256]u8
	for _ in 0 ..< 200 {
		n := diri_fd_read_nonblock(mfd, raw_data(buf[:]), i32(len(buf)))
		if n > 0 do strings.write_bytes(&out, buf[:n])
		s := strings.to_string(out)
		if strings.contains_rune(s, '>') do break
		time.sleep(10 * time.Millisecond)
	}
	code: i32
	for _ in 0 ..< 100 {
		if diri_proc_wait_nonblock(pid, &code) != 0 do break
		time.sleep(10 * time.Millisecond)
	}
	s := strings.to_string(out)
	a, b := strings.index_byte(s, '<'), strings.index_byte(s, '>')
	return a >= 0 && b > a ? s[a + 1:b] : s
}

// Diri opened from the Dock has no locale; its terminals still get a UTF-8 character set, and
// nothing else (no LANG, so the language and formats of programs stay as they were).
@(test)
test_terminal_without_a_locale_gets_utf8 :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		test_app_wide_lock() // changes this process's environment
		defer test_app_wide_unlock()
		seen := pty_locale_seen(t, "", "", "")
		when ODIN_OS == .Darwin {
			testing.expect_value(t, seen, "|en_US.UTF-8|")
		} else {
			testing.expectf(t, strings.has_prefix(seen, "|") && strings.has_suffix(seen, ".UTF-8|"), "got %q", seen)
		}
	}
}

// A locale the user chose, by any of the three names, is left exactly as it was.
@(test)
test_terminal_keeps_the_users_own_locale :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		test_app_wide_lock()
		defer test_app_wide_unlock()
		testing.expect_value(t, pty_locale_seen(t, "", "", "ro_RO.UTF-8"), "||ro_RO.UTF-8")
		testing.expect_value(t, pty_locale_seen(t, "", "de_DE.ISO8859-1", ""), "|de_DE.ISO8859-1|")
		testing.expect_value(t, pty_locale_seen(t, "C", "", ""), "C||")
	}
}

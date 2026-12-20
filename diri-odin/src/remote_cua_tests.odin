package diri

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// A host that takes its time doesn't hold up the daemon's loop, and the answer outlives the daemon.
@(test)
test_remote_cua_never_waits_for_a_host :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir := strings.concatenate({TEST_TMP, "/diri-rcua-test"})
	os.remove_all(dir)
	os.make_directory_all(dir)
	was := g_test_data_dir
	g_test_data_dir = dir
	defer {
		remote_cua_forget()
		os.unset_env("DIRI_CUA_DRIVER")
		g_test_data_dir = was
		os.remove_all(dir)
		delete(dir)
	}
	bin := strings.concatenate({dir, "/diri-cua"}, context.temp_allocator)
	_ = os.write_entire_file(bin, transmute([]u8)string("#!/bin/sh\necho x >> \"$0.ran\"\nsleep 1\n[ \"$2\" = away ] && exit 1\necho /opt/cua\n"))
	_ = os.chmod(bin, os.perm(0o755))
	_ = os.set_env("DIRI_CUA_DRIVER", bin)
	from := time.tick_now()
	testing.expect_value(t, remote_cua_path("forge"), "")
	testing.expect_value(t, remote_cua_path("away"), "")
	testing.expect_value(t, remote_cua_path("away"), "")
	testing.expect(t, time.duration_milliseconds(time.tick_since(from)) < 500, "doesn't wait")
	for _ in 0 ..< 500 {
		if len(remote_cua_path("forge")) > 0 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, remote_cua_path("forge"), "/opt/cua")
	time.sleep(300 * time.Millisecond)
	_ = remote_cua_path("away")
	ran, _ := os.read_entire_file_from_path(strings.concatenate({bin, ".ran"}, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, strings.count(string(ran), "x"), 2) // the one that failed isn't asked again at once
	_ = os.set_env("DIRI_CUA_DRIVER", "/usr/bin/false")
	remote_cua_forget() // the next daemon
	testing.expect_value(t, remote_cua_path("forge"), "/opt/cua")
	time.sleep(200 * time.Millisecond)
}

// The daemon's loop starts remote turns: one host that stalls would stop every chat.
@(test)
test_remote_turn_starts_while_its_host_stalls :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir := strings.concatenate({TEST_TMP, "/diri-rcua-test2"})
	os.remove_all(dir)
	os.make_directory_all(dir)
	was := g_test_data_dir
	g_test_data_dir = dir
	defer {
		os.unset_env("DIRI_CUA_DRIVER")
		g_test_data_dir = was
		os.remove_all(dir)
		delete(dir)
	}
	bin := strings.concatenate({dir, "/diri-cua"}, context.temp_allocator)
	_ = os.write_entire_file(bin, transmute([]u8)string("#!/bin/sh\nsleep 3\nexit 1\n"))
	_ = os.chmod(bin, os.perm(0o755))
	_ = os.set_env("DIRI_CUA_DRIVER", bin)
	from := time.tick_now()
	for _ in 0 ..< 2 do _ = remote_chat_cua_extra_args("stalled", .Claude, "t", false)
	ms := time.duration_milliseconds(time.tick_since(from))
	testing.expectf(t, ms < 500, "two messages held the loop for %.0f ms", ms)
}

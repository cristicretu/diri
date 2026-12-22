package diri

// Remote hosts: deterministic tests. No real host is ever contacted: a fake `ssh` drops its
// options and runs the command locally under a fixture HOME, so the real bootstrap script, the
// real helper (build/host/diri-odin-host-darwin-arm64, built by host/build.sh) and real holders
// run against a throwaway directory. Every holder a test starts is killed before it returns.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"
import rp "../rproto"

@(private = "file")
FAKE_SSH :: `#!/bin/sh
# Fake ssh for tests: skip options, take the host, run the command locally (HOME = fixture).
while [ $# -gt 0 ]; do
  case "$1" in
    -o|-p|-l|-i|-F|-J) shift 2 ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done
host="$1"; shift
case "$host" in
  unreachable*) echo "ssh: connect to host $host port 22: Connection refused" >&2; exit 255 ;;
  noisy*) echo "Welcome to the fixture host"; echo "motd line" ;;
esac
if [ -f "$HOME/../corrupt" ] && [ "${1#*DIRI-INSTALLED}" != "$1" ]; then
  LC_ALL=C tr 'A' 'B' | /bin/sh -c "$*"
  exit $?
fi
exec /bin/sh -c "$*"
`

@(private = "file")
Fixture :: struct {
	root:     string, // temp dir: fake ssh, artifacts, HOME
	home:     string,
	art_dir:  string,
	host_bin: string,
	sha:      string,
	build:    string,
}

@(private = "file")
fixture_counter: int

// Fixture tests share g_remote_cfg and the process env: one at a time (remote_storm_tests.odin too).
g_fixture_mu: sync.Mutex

@(private = "file")
fixture_make :: proc(t: ^testing.T, corrupt_manifest := false) -> (f: Fixture, ok: bool) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_fixture_mu)
	defer if !ok do sync.mutex_unlock(&g_fixture_mu)
	cwd, _ := os.get_working_directory(context.temp_allocator)
	man_path := ""
	for cand in ([]string{"build/host/manifest.tsv", "../build/host/manifest.tsv", "diri-odin/build/host/manifest.tsv"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(p) {
			man_path = p
			break
		}
	}
	if len(man_path) == 0 {
		testing.fail_now(t, "build/host/manifest.tsv missing: run diri-odin/host/build.sh (or ./build.sh)")
	}
	src_dir := man_path[:strings.last_index_byte(man_path, '/')]
	data, _ := os.read_entire_file_from_path(man_path, context.temp_allocator)
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		fs := strings.split(line, "\t", context.temp_allocator)
		if len(fs) == 4 && fs[0] == "darwin-arm64" {
			f.build = strings.clone(fs[1])
			f.sha = strings.clone(fs[2])
			f.host_bin = strings.concatenate({src_dir, "/", fs[3]})
		}
	}
	if len(f.host_bin) == 0 {
		testing.fail_now(t, "no darwin-arm64 helper in the manifest")
	}
	fixture_counter += 1
	// Short root: holder socket paths (HOME/.diri-odin-host/s/<sid>.sock) must fit in 104 bytes.
	f.root = fmt.aprintf("/tmp/drt%d-%d", posix.getpid(), fixture_counter)
	_ = os.remove_all(f.root)
	_ = os.make_directory_all(strings.concatenate({f.root, "/home"}, context.temp_allocator))
	_ = os.make_directory_all(strings.concatenate({f.root, "/art"}, context.temp_allocator))
	f.home = strings.concatenate({f.root, "/home"})
	f.art_dir = strings.concatenate({f.root, "/art"})
	bin, _ := os.read_entire_file_from_path(f.host_bin, context.temp_allocator)
	_ = os.write_entire_file(strings.concatenate({f.art_dir, "/diri-odin-host-darwin-arm64"}, context.temp_allocator), bin)
	sha := f.sha
	if corrupt_manifest do sha = "00000000000000000000000000000000000000000000000000000000deadbeef"
	_ = os.write_entire_file(strings.concatenate({f.art_dir, "/manifest.tsv"}, context.temp_allocator),
		transmute([]u8)fmt.tprintf("darwin-arm64\t%s\t%s\tdiri-odin-host-darwin-arm64\n", f.build, sha))
	ssh := strings.concatenate({f.root, "/ssh"}, context.temp_allocator)
	_ = os.write_entire_file(ssh, transmute([]u8)string(FAKE_SSH))
	posix.chmod(strings.clone_to_cstring(ssh, context.temp_allocator), posix.S_IRWXU)
	g_remote_cfg = Remote_Config{
		ssh_path = strings.concatenate({f.root, "/ssh"}),
		artifact_dir = f.art_dir,
		extra_env = make([]string, 2),
	}
	g_remote_cfg.extra_env[0] = strings.concatenate({"HOME=", f.home})
	g_remote_cfg.extra_env[1] = fmt.aprintf("DIRI_HOST_TEST_OWNER=%d", posix.getpid()) // holders end with this run, even one that crashes
	return f, true
}

// Kills every holder under the fixture HOME (via the holder protocol), then removes the tree.
@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	context.allocator = runtime.heap_allocator()
	sdir := strings.concatenate({f.home, "/.diri-odin-host/s"}, context.temp_allocator)
	if fis, err := os.read_directory_by_path(sdir, -1, context.temp_allocator); err == nil {
		for fi in fis {
			if !strings.has_suffix(fi.name, ".sock") do continue
			fd := diri_uds_connect(strings.clone_to_cstring(strings.concatenate({sdir, "/", fi.name}, context.temp_allocator), context.temp_allocator))
			if fd < 0 do continue
			buf: [dynamic]u8
			rp.write_hello(&buf, f.build)
			rp.write_sid(&buf, .Kill, fi.name[:len(fi.name) - 5])
			diri_fd_write_all(fd, raw_data(buf[:]), i32(len(buf)))
			delete(buf)
			time.sleep(20 * time.Millisecond)
			diri_fd_close(fd)
		}
	}
	time.sleep(50 * time.Millisecond)
	_ = os.remove_all(f.root)
	delete(f.root); delete(f.home); delete(f.art_dir); delete(f.host_bin); delete(f.sha); delete(f.build)
	for e in g_remote_cfg.extra_env do delete(e)
	delete(g_remote_cfg.extra_env)
	delete(g_remote_cfg.ssh_path)
	g_remote_cfg = {}
	sync.mutex_unlock(&g_fixture_mu)
}

@(private = "file")
wait_state :: proc(cn: ^Remote_Conn, want: Remote_Host_State, ms: int) -> bool {
	for _ in 0 ..< ms / 20 {
		if remote_conn_state(cn) == want do return true
		time.sleep(20 * time.Millisecond)
	}
	return remote_conn_state(cn) == want
}

@(private = "file")
installed_path :: proc(f: ^Fixture) -> string {
	return strings.concatenate({f.home, "/.diri-odin-host/bin/diri-odin-host-", f.build}, context.temp_allocator)
}

@(private = "file")
bin_dir_entries :: proc(f: ^Fixture) -> (helpers, temps: int) {
	fis, err := os.read_directory_by_path(strings.concatenate({f.home, "/.diri-odin-host/bin"}, context.temp_allocator), -1, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if strings.has_prefix(fi.name, ".tmp-") do temps += 1
		if strings.has_prefix(fi.name, "diri-odin-host-") do helpers += 1
	}
	return
}

// ── Pure parsing / persistence ───────────────────────────────────────────────

@(test)
test_remote_ssh_config_parse :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := `# comment
Host forge
    HostName 100.64.0.7
    User cristi
Host *.internal !bastion
Host build-1 build-2
  Hostname=10.0.0.2
Match host foo
  HostName ignored
Include config.d/*
Host -evil
`
	out: [dynamic]Remote_Cand
	inc: [dynamic]string
	remote_parse_ssh_config(cfg, &out, &inc)
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0].name, "forge")
	testing.expect_value(t, out[0].detail, "100.64.0.7")
	testing.expect_value(t, out[1].name, "build-1")
	testing.expect_value(t, out[2].detail, "10.0.0.2")
	testing.expect_value(t, len(inc), 1)
	testing.expect_value(t, inc[0], "config.d/*")
}

@(test)
test_remote_tailscale_parse :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	js := `{"Self":{"DNSName":"mac.tail1.ts.net.","HostName":"Mac"},
"Peer":{"nodekey:a":{"DNSName":"forge.tail1.ts.net.","HostName":"forge","OS":"linux","Online":true},
        "nodekey:b":{"DNSName":"","HostName":"Phone X","OS":"iOS","Online":false}}}`
	out: [dynamic]Remote_Cand
	remote_parse_tailscale(transmute([]u8)string(js), &out)
	testing.expect_value(t, len(out), 1) // "phone x" is not a valid ssh target
	testing.expect_value(t, out[0].name, "forge")
	testing.expect_value(t, out[0].detail, "linux")
	testing.expect(t, out[0].online)
	testing.expect_value(t, out[0].source, Remote_Cand_Source.Tailscale)
}

@(test)
test_remote_hosts_and_sessions_json_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	hosts := []Remote_Host_Entry{{name = "forge", added = 1700000000}, {name = "user@box.example:22", added = 1}}
	js := remote_hosts_json(hosts)
	back := remote_parse_hosts(transmute([]u8)js)
	testing.expect_value(t, len(back), 2)
	testing.expect_value(t, back[0].name, "forge")
	testing.expect_value(t, back[0].added, i64(1700000000))
	testing.expect_value(t, back[1].name, "user@box.example:22")
	// Hand-edited junk is dropped: invalid names, duplicates.
	junk := `{"version":1,"hosts":[{"name":"-oProxyCommand=x"},{"name":"forge"},{"name":"forge"},{"name":"a b"}]}`
	testing.expect_value(t, len(remote_parse_hosts(transmute([]u8)string(junk))), 1)

	recs := []Remote_Record{{sid = "a1b2c3d4e5f6", host = "forge", agent = .Claude, cwd = "/home/c/diri", project = "/Users/me/diri", title = "Claude \"x\"", parent = "t-1", ts = 42}}
	rj := remote_sessions_json(recs)
	rb := remote_parse_sessions(transmute([]u8)rj)
	testing.expect_value(t, len(rb), 1)
	testing.expect_value(t, rb[0].sid, "a1b2c3d4e5f6")
	testing.expect_value(t, rb[0].agent, Tui_Agent_Kind.Claude)
	testing.expect_value(t, rb[0].title, "Claude \"x\"")
	testing.expect_value(t, rb[0].parent, "t-1")
	testing.expect_value(t, rb[0].ts, i64(42))
}

@(test)
test_remote_platform_and_script_safety :: proc(t: ^testing.T) {
	testing.expect_value(t, remote_platform_key("Linux", "x86_64"), "linux-amd64")
	testing.expect_value(t, remote_platform_key("Linux", "aarch64"), "linux-arm64")
	testing.expect_value(t, remote_platform_key("Darwin", "arm64"), "darwin-arm64")
	testing.expect_value(t, remote_platform_key("Darwin", "x86_64"), "") // Rosetta / Intel Macs unsupported
	testing.expect_value(t, remote_platform_key("FreeBSD", "amd64"), "")
	testing.expect_value(t, remote_platform_key("Linux", "riscv64"), "")
	testing.expect(t, remote_valid_target("forge"))
	testing.expect(t, remote_valid_target("cristi@100.64.0.7"))
	testing.expect(t, !remote_valid_target("-oProxyCommand=touch /tmp/x"))
	testing.expect(t, !remote_valid_target("forge;rm"))
	testing.expect(t, !remote_valid_target("a b"))
	arts := []Remote_Artifact{{platform = "linux-amd64", build = "0123456789abcdef", sha = "aa", path = "/x"}}
	sc := remote_exec_script(arts)
	// One single-quoted word for the remote login shell: no inner single quotes or backslashes.
	testing.expect(t, strings.has_prefix(sc, "sh -c '") && strings.has_suffix(sc, "'"))
	testing.expect_value(t, strings.count(sc, "'"), 2)
	testing.expect_value(t, strings.count(sc, "\\"), 0)
	inst := remote_install_script(arts[0], "abcd")
	testing.expect_value(t, strings.count(inst, "'"), 2)
	testing.expect(t, strings.contains(inst, ".tmp-abcd"))
}

// ── Bootstrap against a fake ssh ─────────────────────────────────────────────

@(test)
test_remote_bootstrap_fresh_installed_concurrent :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)

	// Two links bootstrap the same fresh home at once ("noisy" prints a motd first).
	a := remote_conn_start("fixture")
	b := remote_conn_start("noisy-fixture")
	okA := wait_state(a, .Online, 30_000)
	okB := wait_state(b, .Online, 30_000)
	testing.expectf(t, okA && okB, "both links online (a=%v b=%v err=%s/%s)", remote_conn_state(a), remote_conn_state(b), remote_conn_err(a), remote_conn_err(b))
	testing.expect(t, a.stat_uploads + b.stat_uploads >= 1)
	remote_conn_stop(a)
	remote_conn_stop(b)

	helpers, temps := bin_dir_entries(&f)
	testing.expect_value(t, helpers, 1)
	testing.expect_value(t, temps, 0) // nonce temp files never linger
	testing.expect_value(t, remote_sha256_file(installed_path(&f)), f.sha)
	st: posix.stat_t
	posix.stat(strings.clone_to_cstring(installed_path(&f), context.temp_allocator), &st)
	testing.expect_value(t, st.st_mode & (posix.S_IRWXU + posix.S_IRWXG + posix.S_IRWXO), posix.S_IRWXU) // 0700

	// Already installed: connects without uploading.
	c := remote_conn_start("fixture")
	testing.expect(t, wait_state(c, .Online, 30_000))
	testing.expect_value(t, c.stat_uploads, 0)
	remote_conn_stop(c)

	// An installed file that does not match the manifest is replaced, never executed.
	_ = os.write_entire_file(installed_path(&f), transmute([]u8)string("#!/bin/sh\necho tampered\n"))
	d := remote_conn_start("fixture")
	testing.expect(t, wait_state(d, .Online, 30_000))
	testing.expect_value(t, d.stat_uploads, 1)
	remote_conn_stop(d)
	testing.expect_value(t, remote_sha256_file(installed_path(&f)), f.sha)
}

@(test)
test_remote_bootstrap_corrupt_artifact_and_transit :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	// Local artifact does not match its manifest: fail closed, nothing uploaded.
	{
		f, ok := fixture_make(t, corrupt_manifest = true)
		if !ok do return
		cn := remote_conn_start("fixture")
		testing.expect(t, wait_state(cn, .Offline, 30_000))
		err := remote_conn_err(cn)
		testing.expectf(t, strings.contains(err, "corrupt"), "error names the corrupt artifact: %s", err)
		testing.expect_value(t, cn.stat_uploads, 0)
		remote_conn_stop(cn)
		helpers, temps := bin_dir_entries(&f)
		testing.expect_value(t, helpers + temps, 0)
		fixture_destroy(&f)
	}
	// Bytes corrupted in transit: the host's sha check rejects it and removes its temp file.
	{
		f, ok := fixture_make(t)
		if !ok do return
		// A marker file, not os.set_env: setenv races with fork/exec on other test threads, whose
		// children then start with a torn environment (and die before printing anything).
		corrupt := strings.concatenate({f.root, "/corrupt"}, context.temp_allocator)
		_ = os.write_entire_file(corrupt, []u8{})
		cn := remote_conn_start("fixture")
		got := false
		for _ in 0 ..< 1500 {
			if e := remote_conn_err(cn); strings.contains(e, "corrupted in transit") {
				got = true
				break
			}
			time.sleep(20 * time.Millisecond)
		}
		testing.expect(t, got)
		remote_conn_stop(cn)
		_ = os.remove(corrupt)
		helpers, temps := bin_dir_entries(&f)
		testing.expect_value(t, helpers, 0)
		testing.expect_value(t, temps, 0)
		fixture_destroy(&f)
	}
	// Unreachable host: offline with ssh's own message, after the retries.
	{
		f, ok := fixture_make(t)
		if !ok do return
		cn := remote_conn_start("unreachable-host")
		testing.expect(t, wait_state(cn, .Offline, 30_000))
		testing.expect(t, strings.contains(remote_conn_err(cn), "Connection refused"))
		remote_conn_stop(cn)
		fixture_destroy(&f)
	}
}

@(test)
test_remote_protocol_version_mismatch :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	pid, fd, efd, sok := remote_spawn_proc({f.host_bin, "serve"})
	testing.expect(t, sok)
	if !sok do return
	buf: [dynamic]u8
	defer delete(buf)
	w, s := rp.begin(&buf, .Hello)
	rp.put_u32(w, rp.MAGIC)
	rp.put_u16(w, rp.MAJOR + 1)
	rp.put_u16(w, 0)
	rp.put_str(w, "ffffffffffffffff")
	rp.end(w, s)
	diri_fd_write_all(i32(fd), raw_data(buf[:]), i32(len(buf)))
	q: rp.Queue
	defer rp.queue_destroy(&q)
	rd: [4096]u8
	got := rp.Msg.None
	code: rp.Err
	for _ in 0 ..< 200 {
		n := posix.read(fd, &rd[0], len(rd))
		if n > 0 do append(&q.buf, ..rd[:n])
		typ, payload, _, st := rp.next_frame(rp.queue_bytes(&q))
		if st == .Ok {
			got = typ
			r := rp.reader(payload)
			code = rp.Err(rp.get_u16(&r))
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, got, rp.Msg.Error)
	testing.expect_value(t, code, rp.Err.Version)
	stv: i32
	exit_code := -1
	for _ in 0 ..< 200 {
		if posix.waitpid(pid, &stv, {.NOHANG}) == pid {
			exit_code = int(posix.WEXITSTATUS(stv))
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, exit_code, 3)
	posix.close(fd)
	posix.close(efd)
}

// ── Sessions: spawn, attach, drop the link, replay exactly what was missed ───

@(private = "file")
read_until :: proc(fd: posix.FD, acc: ^[dynamic]u8, needle: string, ms: int) -> bool {
	rd: [8192]u8
	for _ in 0 ..< ms / 10 {
		for {
			n := posix.read(fd, &rd[0], len(rd))
			if n <= 0 do break
			append(acc, ..rd[:n])
		}
		if strings.contains(string(acc[:]), needle) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

// Reads until the other side says it is done.
@(private = "file")
rt_eof :: proc(fd: posix.FD, ms: int) -> bool {
	rd: [8192]u8
	for _ in 0 ..< ms / 10 {
		if posix.read(fd, &rd[0], len(rd)) == 0 do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(private = "file")
spawn_frame :: proc(sid: string, argv: []string) -> []u8 {
	frame := make([dynamic]u8)
	rp.write_spawn(&frame, rp.Spawn_Req{sid = sid, agent = "Shell", title = "t", argv = argv, env = {"TERM=xterm-256color"}, cols = 80, rows = 24})
	return frame[:]
}

@(test)
test_remote_holder_replay_after_disconnect :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	g_remote_cfg.ping_ms = 200
	g_remote_cfg.dead_ms = 1500
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return

	// 600 numbered lines over ~3 s, then idle.
	sid := "aaaa00000001"
	script := "i=0; while [ $i -lt 600 ]; do i=$((i+1)); echo L$i.; [ $((i % 20)) -eq 0 ] && sleep 0.1; done; echo DONE; sleep 60"
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = spawn_frame(sid, {"/bin/sh", "-c", script})})
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 80, rows = 24})
	acc: [dynamic]u8
	defer delete(acc)
	if !testing.expect(t, read_until(sv[0], &acc, "L60.", 15_000)) {
		fmt.eprintfln("acc=%q err=%s state=%v", string(acc[:]), remote_conn_err(cn), remote_conn_state(cn))
		return
	}

	// Drop the link mid-stream (kills ssh and the serve under it; the holder keeps running).
	if pid := cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
	testing.expect(t, wait_state(cn, .Reconnecting, 10_000) || remote_conn_state(cn) == .Online)
	testing.expect(t, wait_state(cn, .Online, 30_000))
	testing.expect(t, cn.stat_connects >= 2)
	testing.expect(t, read_until(sv[0], &acc, "DONE", 30_000))
	posix.close(sv[0])

	// Every line exactly once, in order: no gap, no duplicate, no reset.
	text := string(acc[:])
	testing.expect(t, !strings.contains(text, "\x1bc"))
	want := 1
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if !strings.has_prefix(l, "L") || !strings.has_suffix(l, ".") do continue
		n := 0
		for ch in transmute([]u8)l[1:len(l) - 1] do n = n * 10 + int(ch - '0')
		if n != want {
			testing.expectf(t, false, "line %d where %d was expected", n, want)
			break
		}
		want += 1
	}
	testing.expect_value(t, want, 601)
}

@(test)
test_remote_ping_timeout_detects_dead_link :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	g_remote_cfg.ping_ms = 150
	g_remote_cfg.dead_ms = 600
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return
	// A link that stays open but never answers (suspended peer, half-dead TCP).
	pid := cn.ssh_pid
	if !testing.expect(t, pid > 1) do return
	posix.kill(-pid, .SIGSTOP)
	t0 := time.tick_now()
	saw := wait_state(cn, .Reconnecting, 5_000)
	posix.kill(-pid, .SIGCONT)
	posix.kill(-pid, .SIGKILL)
	testing.expect(t, saw)
	testing.expectf(t, time.duration_milliseconds(time.tick_since(t0)) < 3000, "dead link noticed within a few pings")
	testing.expect(t, wait_state(cn, .Online, 30_000)) // and it comes back
}

// ── Project identity across machines ─────────────────────────────────────────

@(test)
test_remote_project_identity_merges_across_machines :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	root := fmt.tprintf("/private/tmp/claude-501/s/794647940353/scratchpad/rid%d", posix.getpid())
	if !os.exists("/private/tmp/claude-501/s/794647940353/scratchpad") do root = fmt.tprintf("/tmp/drid%d", posix.getpid())
	defer _ = os.remove_all(root)
	local := strings.concatenate({root, "/mac/diri"}, context.temp_allocator)
	remote_clone := strings.concatenate({root, "/vps/src/diri"}, context.temp_allocator)
	other := strings.concatenate({root, "/mac/other"}, context.temp_allocator)
	for d in ([]string{local, remote_clone, other}) do _ = os.make_directory_all(strings.concatenate({d, "/.git"}, context.temp_allocator))
	_ = os.write_entire_file(strings.concatenate({local, "/.git/config"}, context.temp_allocator), transmute([]u8)string("[remote \"origin\"]\n\turl = git@github.com:cristicretu/diri.git\n"))
	_ = os.write_entire_file(strings.concatenate({remote_clone, "/.git/config"}, context.temp_allocator), transmute([]u8)string("[remote \"origin\"]\n\turl = https://github.com/cristicretu/diri\n"))
	_ = os.write_entire_file(strings.concatenate({other, "/.git/config"}, context.temp_allocator), transmute([]u8)string("[remote \"origin\"]\n\turl = git@github.com:someone/else.git\n"))
	// A subdirectory of the remote clone (an agent's cwd) resolves to the same repo.
	_ = os.make_directory_all(strings.concatenate({remote_clone, "/crates/x"}, context.temp_allocator))
	key := rp.repo_origin_for_dir(strings.concatenate({remote_clone, "/crates/x"}, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, key, "github.com/cristicretu/diri")

	app := new(App_State)
	defer free(app)
	app.group_count = 2
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], other)
	app.groups[1].path_len = copy(app.groups[1].path_buf[:], local)
	defer remote_origins_destroy()
	testing.expect_value(t, remote_project_for_origin(app, key), local)
	testing.expect_value(t, remote_project_for_origin(app, "github.com/nobody/nothing"), "")

	// The adopted row lands in that folder (group 1), as a remote row with the server identity.
	r := Remote_Record{sid = "bbbb00000001", host = "forge", agent = .Claude, project = local, cwd = remote_clone, ts = 1}
	idx := remote_make_row(app, r, false)
	testing.expect(t, idx >= 0)
	testing.expect_value(t, app.agents[idx].group, 1)
	testing.expect(t, remote_agent_is(&app.agents[idx]))
	testing.expect_value(t, remote_agent_sid(&app.agents[idx]), "bbbb00000001")
	testing.expect_value(t, remote_make_row(app, r, false), idx) // idempotent
}

// ── Sidebar: children nested under the parent, collapse toggle ───────────────

@(test)
test_remote_sidebar_children_nest_and_collapse :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
	}
	app.locale = .EN
	app.group_count = 1
	copy(app.groups[0].name_buf[:], "diri"); app.groups[0].name_len = 4
	now := i64(2_000_000_000)
	mk :: proc(app: ^App_State, i: int, id, parent: string, ts: i64) {
		app.agents[i] = Agent_Thread{data = Terminal_Data{}, group = 0, sort_ts = ts}
		a := &app.agents[i]
		a.id_len = copy(a.id_buf[:], id)
		a.parent_id_len = copy(a.parent_id_buf[:], parent)
		a.title_len = copy(a.title_buf[:], id)
	}
	mk(app, 0, "lead", "", now - 100)
	for k in 1 ..= 10 do mk(app, k, fmt.tprintf("r:c%010d", k), "lead", now - 50 + i64(k))
	mk(app, 11, "solo", "", now - 10)
	app.agent_count = 12
	app.active_agent = 11

	sbg_rebuild(app, now)
	c := &app.sbg
	// Every child is its own row, nested (depth 1) right under the parent; nothing is folded.
	testing.expect_value(t, c.count, 12)
	lead_at := -1
	for k in 0 ..< c.count do if c.items[k].idx == 0 do lead_at = k
	testing.expect(t, lead_at >= 0)
	for k in 1 ..= 10 {
		testing.expect_value(t, int(c.items[lead_at + k].depth), 1)
	}
	testing.expect(t, sbg_tree_has_kids(app, 0))
	testing.expect(t, !sbg_tree_has_kids(app, 11))

	// Collapse: the children leave the list, the parent stays.
	sbg_tree_toggle(app, 0)
	sbg_rebuild(app, now)
	testing.expect_value(t, c.count, 2)
	testing.expect(t, sbg_tree_has_kids(app, 0)) // still known to have children (chevron stays)

	// A collapsed parent still lists the open session, and only that one.
	app.active_agent = 3
	sbg_rebuild(app, now)
	testing.expect_value(t, c.count, 3)

	// Expand again.
	app.active_agent = 11
	sbg_tree_toggle(app, 0)
	sbg_rebuild(app, now)
	testing.expect_value(t, c.count, 12)
}

@(test)
test_sidebar_tree_collapse_persists_across_relaunch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(2_000_000_000)
	setup :: proc(now: i64) -> ^App_State {
		app := new(App_State)
		app.locale = .EN
		app.group_count = 1
		copy(app.groups[0].name_buf[:], "diri"); app.groups[0].name_len = 4
		mk :: proc(app: ^App_State, i: int, kind: Session_Kind, id, parent: string, ts: i64) {
			app.agents[i] = Agent_Thread{data = session_data_empty(kind), group = 0, sort_ts = ts}
			a := &app.agents[i]
			a.id_len = copy(a.id_buf[:], id)
			a.parent_id_len = copy(a.parent_id_buf[:], parent)
			a.title_len = copy(a.title_buf[:], id)
		}
		mk(app, 0, .Chat, "t-parent", "", now - 100)
		mk(app, 1, .Chat, "t-kid-1", "t-parent", now - 50)
		mk(app, 2, .Chat, "t-kid-2", "t-parent", now - 40)
		mk(app, 3, .Chat, "t-solo", "", now - 10)
		app.agent_count = 4
		app.active_agent = 3
		return app
	}

	a := setup(now)
	defer free(a)
	sbg_rebuild(a, now)
	testing.expect_value(t, a.sbg.count, 4)

	sig0 := layout_signature(a)
	sbg_tree_toggle(a, 0)
	testing.expect(t, layout_signature(a) != sig0, "toggling parent changes layout signature")
	sbg_rebuild(a, now)
	testing.expect_value(t, a.sbg.count, 2)

	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(a, &sb)
	saved := strings.to_string(sb)
	testing.expect(t, strings.contains(saved, `"collapsed_trees":["t-parent"]`), "collapsed parent serialized")

	// Relaunch into a fresh App_State: parent stays collapsed and children stay hidden.
	b := setup(now)
	defer free(b)
	layout_restore_from_bytes(b, transmute([]u8)saved)
	testing.expect(t, b.sbg.dirty, "restore marks sidebar dirty")
	sbg_rebuild(b, now)
	testing.expect_value(t, b.sbg.count, 2)
	testing.expect(t, sbg_tree_is_collapsed(b, 0))
	testing.expect(t, sbg_tree_has_kids(b, 0))

	// A late-arriving parent (e.g. daemon terminal added after layout restore) also stays collapsed.
	c := new(App_State)
	defer free(c)
	c.locale = .EN
	c.group_count = 1
	copy(c.groups[0].name_buf[:], "diri"); c.groups[0].name_len = 4
	layout_restore_from_bytes(c, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[],"active":{"home":""},"collapsed_trees":["dt0123456789abcdef","dt0123456789abcdef","",123,null]}`))
	testing.expect_value(t, c.sbg.tree.count, 1)
	c.agents[0] = Agent_Thread{data = Terminal_Data{}, group = 0, sort_ts = now - 10}
	c.agents[0].id_len = copy(c.agents[0].id_buf[:], "dt0123456789abcdef")
	c.agents[1] = Agent_Thread{data = Terminal_Data{}, group = 0, sort_ts = now - 5}
	c.agents[1].id_len = copy(c.agents[1].id_buf[:], "dtfedcba9876543210")
	c.agents[1].parent_id_len = copy(c.agents[1].parent_id_buf[:], "dt0123456789abcdef")
	c.agent_count = 2
	c.active_agent = -1
	sbg_rebuild(c, now)
	testing.expect_value(t, c.sbg.count, 1)
	testing.expect(t, sbg_tree_is_collapsed(c, 0))

	// Expanding removes it from layout.json so the next launch opens it expanded.
	sbg_tree_toggle(b, 0)
	sb2 := strings.builder_make(context.temp_allocator)
	layout_serialize(b, &sb2)
	testing.expect(t, !strings.contains(strings.to_string(sb2), "collapsed_trees"), "expanded parent omitted")
}

// ── Foreground program from the host, clone lookup, checkout menu ────────────

@(test)
test_remote_fg_report_and_clone_lookup :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	// A clone of the project on the "host", on branch feat/x.
	clone := strings.concatenate({f.home, "/src/proj"}, context.temp_allocator)
	_ = os.make_directory_all(strings.concatenate({clone, "/.git"}, context.temp_allocator))
	_ = os.write_entire_file(strings.concatenate({clone, "/.git/config"}, context.temp_allocator), transmute([]u8)string("[remote \"origin\"]\n\turl = git@github.com:someone/proj.git\n"))
	_ = os.write_entire_file(strings.concatenate({clone, "/.git/HEAD"}, context.temp_allocator), transmute([]u8)string("ref: refs/heads/feat/x\n"))

	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return

	// Clone lookup: Pending, then Found with its branch; an unknown repo is Missing.
	st, _, _ := remote_repo_lookup(cn, "github.com/someone/proj")
	testing.expect_value(t, st, Remote_Repo_State.Pending)
	_, _, _ = remote_repo_lookup(cn, "github.com/nobody/none")
	path, branch: string
	for _ in 0 ..< 500 {
		st, path, branch = remote_repo_lookup(cn, "github.com/someone/proj")
		if st != .Pending do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, st, Remote_Repo_State.Found)
	testing.expect_value(t, path, clone)
	testing.expect_value(t, branch, "feat/x")
	st2: Remote_Repo_State
	for _ in 0 ..< 500 {
		st2, _, _ = remote_repo_lookup(cn, "github.com/nobody/none")
		if st2 != .Pending do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, st2, Remote_Repo_State.Missing)

	// Foreground program: the holder reports `sleep 30` once the shell execs it.
	sid := "eeee00000001"
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = spawn_frame(sid, {"/bin/sh", "-c", "echo go; exec /bin/sleep 30"})})
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 80, rows = 24})
	defer posix.close(sv[0])
	exe: string
	argv: []string
	pid: i32
	for _ in 0 ..< 500 {
		sync.mutex_lock(&cn.mu)
		for e in cn.fgs {
			if e.sid == sid && strings.has_suffix(e.exe, "sleep") {
				exe = strings.clone(e.exe, context.temp_allocator)
				argv = make([]string, len(e.argv), context.temp_allocator)
				for a, i in e.argv do argv[i] = strings.clone(a, context.temp_allocator)
				pid = e.pid
			}
		}
		sync.mutex_unlock(&cn.mu)
		if len(exe) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	if len(exe) == 0 {
		sync.mutex_lock(&cn.mu)
		for e in cn.fgs do fmt.eprintfln("fg sid=%s exe=%s argv=%v", e.sid, e.exe, e.argv)
		sync.mutex_unlock(&cn.mu)
	}
	testing.expectf(t, len(exe) > 0, "holder reported the foreground program")
	testing.expect(t, pid > 0)
	testing.expect_value(t, len(argv), 2)
	if len(argv) == 2 do testing.expect_value(t, argv[1], "30")
	// The app names the row from it like a local terminal.
	ts := new(Term_Session)
	defer free(ts)
	testing.expect(t, remote_fg_apply(ts, pid, exe, argv, "/tmp", 1.0))
	testing.expect_value(t, term_prog_name(&ts.tn.prog), "sleep")
	testing.expect(t, !ts.tn.prog.at_shell)
	testing.expect(t, !remote_fg_apply(ts, pid, exe, argv, "/tmp", 2.0)) // same report: no change
}

// Closing a terminal on a host ends a program that ignores being asked, a few seconds later.
@(test)
test_remote_close_kills_what_ignores_it :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return
	sid := "eeee00000002"
	file := strings.concatenate({f.home, "/pid"}, context.temp_allocator)
	script := strings.concatenate({"trap '' HUP TERM; echo $$ > ", file, "; exec /bin/sleep 60"}, context.temp_allocator)
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = spawn_frame(sid, {"/bin/sh", "-c", script})})
	pid := 0
	for _ in 0 ..< 500 {
		data, _ := os.read_entire_file_from_path(file, context.temp_allocator)
		pid = strconv.parse_int(strings.trim_space(string(data))) or_else 0
		if pid > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	if !testing.expect(t, pid > 0, "it runs on the host") do return
	time.sleep(300 * time.Millisecond)
	remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(sid)})
	time.sleep(1500 * time.Millisecond)
	testing.expect(t, diri_proc_start_us(i32(pid)) != 0, "it gets time to end")
	for _ in 0 ..< 500 {
		if diri_proc_start_us(i32(pid)) == 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, diri_proc_start_us(i32(pid)), 0)
}

// The host counts the background jobs of a shell at its prompt, says when one ended without a word, and
// closing the terminal ends them, nohup or not.
@(test)
test_remote_background_jobs :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return
	sid := "eeee00000003"
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = spawn_frame(sid, {"/bin/bash", "--norc", "--noprofile", "-i"})})
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 80, rows = 24})
	defer posix.close(sv[0])
	type :: proc(fd: posix.FD, line: string) {_ = posix.write(fd, raw_data(line), uint(len(line)))}
	jobs :: proc(cn: ^Remote_Conn, sid: string, want: int) -> bool {
		for _ in 0 ..< 500 {
			sync.mutex_lock(&cn.mu)
			got := -1
			for e in cn.fgs do if e.sid == sid do got = e.jobs
			sync.mutex_unlock(&cn.mu)
			if got == want do return true
			time.sleep(20 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, jobs(cn, sid, 0), "none at first")
	file := strings.concatenate({f.home, "/jobs-pid"}, context.temp_allocator)
	type(sv[0], strings.concatenate({"nohup /bin/sleep 631 >/dev/null 2>&1 & echo $! > ", file, "\n"}, context.temp_allocator))
	testing.expect(t, jobs(cn, sid, 1), "one job")
	type(sv[0], "/bin/sleep 2 | /bin/sleep 2 &\n")
	testing.expect(t, jobs(cn, sid, 2), "a pipeline is one more")
	testing.expect(t, jobs(cn, sid, 1), "it ended without a word")
	data, _ := os.read_entire_file_from_path(file, context.temp_allocator)
	pid := strconv.parse_int(strings.trim_space(string(data))) or_else 0
	if !testing.expect(t, pid > 1 && diri_proc_start_us(i32(pid)) != 0) do return
	remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(sid)})
	for _ in 0 ..< 500 {
		if diri_proc_start_us(i32(pid)) == 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, diri_proc_start_us(i32(pid)), 0)
}

@(test)
test_remote_checkout_menu_layout :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps g_remote, which other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	app := new(App_State)
	defer free(app)
	saved := g_remote
	defer g_remote = saved
	g_remote = {}
	defer {
		delete(g_remote.hosts)
		delete(g_remote.conns)
	}
	defer delete(app.checkout.branches)
	append(&app.checkout.branches, "main", "fix/a", "fix/b")
	saved_menu := g_ckm.menu
	defer g_ckm.menu = saved_menu
	// Branch: this folder, then the branches.
	g_ckm.menu = .Branch
	L := ckm_layout(app)
	testing.expect_value(t, L.count, 4)
	testing.expect(t, !L.search, "three branches need no search")
	testing.expect_value(t, ckm_initial_index(app, &L), 0)
	ckm_execute(app, &L, 2)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "fix/a")
	testing.expect_value(t, ckm_initial_index(app, &L), 2) // one choice, one checkmark
	for i in 1 ..< L.count do testing.expect(t, ckm_row(&L, i).y >= ckm_row(&L, i - 1).y + CKM_ROW_H)

	// Machine: this Mac, the hosts, Connect a host….
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"}, Remote_Host_Entry{name = "gpu-box"})
	append(&g_remote.conns, nil, nil)
	g_ckm.menu = .Machine
	L = ckm_layout(app)
	testing.expect_value(t, L.count, 4)
	testing.expect_value(t, ckm_initial_index(app, &L), 0)
	testing.expect_value(t, L.rows[3].kind, Ckm_Kind.Connect_Host)
	ckm_execute(app, &L, 1)
	testing.expect_value(t, g_remote.machine, 1)
	testing.expect_value(t, ckm_initial_index(app, &L), 1)
	testing.expect_value(t, remote_machine_label(app), "forge") // no link: no branch claimed

	// The pills share a narrow pane without leaving it.
	lg := Launchpad_Geom{project_pill_r = {0, 0, 150, 24}, checkout_pill_r = {158, 0, 130, 24}, has_checkout = true}
	remote_machine_chip_layout(app, &lg, 10, 300)
	testing.expect(t, lg.project_pill_r.x >= 9.9 && lg.checkout_pill_r.x + lg.checkout_pill_r.w <= 310.1)
	testing.expect(t, lg.project_pill_r.x + lg.project_pill_r.w < lg.machine_pill_r.x && lg.machine_pill_r.x + lg.machine_pill_r.w < lg.checkout_pill_r.x)
	ckm_execute(app, &L, 0)
	testing.expect_value(t, g_remote.machine, 0)
}

@(test)
test_settings_hosts_nav_position :: proc(t: ^testing.T) {
	seen: [len(Settings_Tab)]bool
	for tab in Settings_Tab do seen[settings_nav_pos(tab)] = true
	for s in seen do testing.expect(t, s)
	testing.expect_value(t, settings_nav_pos(.Hosts), 10)
	testing.expect_value(t, settings_nav_pos(.Mcp), settings_nav_pos(.Computer_Use) + 1) // MCP servers under Computer use
	testing.expect_value(t, settings_nav_pos(.About), len(Settings_Tab) - 1) // About stays last
}

@(test)
test_settings_hosts_remove_confirms_live_sessions :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps g_remote, which other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	app := new(App_State)
	defer free(app)
	saved, saved_set := g_remote, g_rset
	defer {g_remote = saved; g_rset = saved_set}
	g_remote = {}
	g_rset = {}
	defer {
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.records)
	}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, nil)
	append(&g_remote.records, Remote_Record{sid = "a1", host = "forge"})
	testing.expect_value(t, remote_host_session_count("forge"), 1)
	g_rset.count = 1
	g_rset.more_r[0] = Rect{500, 100, 26, 24}
	testing.expect(t, remote_settings_click(app, 510, 110)) // ⋯ opens the menu
	testing.expect(t, g_rset.menu_open && !g_rset.confirm)
	g_rset.item_r = Rect{400, 130, 180, 28}
	testing.expect(t, remote_settings_click(app, 450, 140)) // Remove asks first: a session still runs
	testing.expect(t, g_rset.menu_open && g_rset.confirm)
	testing.expect_value(t, len(g_remote.hosts), 1)
	testing.expect(t, remote_settings_escape())
	testing.expect(t, !g_rset.menu_open && !g_rset.confirm)
	testing.expect_value(t, len(g_remote.hosts), 1)
}

// ── Chat turns on a host (remote_chat.odin) ──────────────────────────────────

@(private = "file")
FAKE_CLAUDE_OK :: `#!/bin/sh
# Fake agent CLI: the prompt as a stream-json line on stdin, then Claude-style stream JSON,
# 300 deltas over ~0.5 s, a result, and (like the real CLI) waiting on stdin until the end.
IFS= read -r first
last=$(printf '%s' "$first" | sed 's/.*"text":"\([^"]*\)".*/\1/')
echo '{"type":"system","subtype":"init","session_id":"sess-remote-1"}'
i=0
while [ $i -lt 300 ]; do
  i=$((i+1))
  printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"w%d "}}}\n' $i
  [ $((i % 30)) -eq 0 ] && sleep 0.05
done
printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"[%s|%s]"}}}\n' "$PWD" "$last"
echo '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-remote-1"}'
cat > /dev/null
`

@(private = "file")
FAKE_CLAUDE_FAIL :: `#!/bin/sh
echo "Not logged in. Run claude login." >&2
exit 3
`

@(private = "file")
chat_fixture :: proc(f: ^Fixture, script: string) {
	bin := strings.concatenate({f.root, "/bin"}, context.temp_allocator)
	_ = os.make_directory_all(bin)
	p := strings.concatenate({bin, "/claude"}, context.temp_allocator)
	_ = os.write_entire_file(p, transmute([]u8)script)
	posix.chmod(strings.clone_to_cstring(p, context.temp_allocator), posix.S_IRWXU)
	g_remote_chat_env = make([]string, 1)
	g_remote_chat_env[0] = strings.concatenate({"PATH=", bin, ":/usr/bin:/bin"})
}

@(private = "file")
chat_fixture_end :: proc() {
	remote_chat_shutdown()
	for e in g_remote_chat_env do delete(e)
	delete(g_remote_chat_env)
	g_remote_chat_env = nil
	remote_kills_destroy()
}

@(private = "file")
chat_daemon :: proc(d: ^Daemon, f: ^Fixture) {
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-remote"), model_id = strings.clone("claude-opus-5-5"),
		host = strings.clone("fixture"), remote_cwd = strings.clone(f.home),
	})
}

@(private = "file")
chat_run :: proc(d: ^Daemon, ms: int, kill_link_at := "") -> bool {
	killed := false
	for _ in 0 ..< ms / 10 {
		daemon_poll_jobs(d)
		if len(d.jobs) == 0 do return true
		if len(kill_link_at) > 0 && !killed && len(d.state.threads[0].messages) > 1 &&
		   strings.contains(d.state.threads[0].messages[1].text, kill_link_at) && len(g_rchat) > 0 {
			if pid := g_rchat[0].cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
			killed = true
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(test)
test_remote_chat_turn_streams_and_survives_link_drop :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_OK)
	defer chat_fixture_end()
	g_remote_cfg.ping_ms = 200
	g_remote_cfg.dead_ms = 1500

	d: Daemon
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "hello there", "", nil, false)
	if !testing.expect_value(t, len(d.jobs), 1) do return
	testing.expect_value(t, d.jobs[0].pid, i32(-1))
	testing.expect(t, chat_run(&d, 30_000, "w60 "), "turn finished")

	th := &d.state.threads[0]
	testing.expect(t, !th.running)
	testing.expectf(t, len(th.last_error) == 0, "no error (got %q)", th.last_error)
	testing.expect_value(t, th.claude_sid, "sess-remote-1") // resume id comes back from the host
	testing.expect(t, g_rchat[0].cn.stat_connects >= 2, "the link was dropped and came back")
	text := th.messages[1].text
	// Every delta exactly once, in order, across the drop; then where it ran and the prompt.
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 300 do fmt.sbprintf(&sb, "w%d ", i)
	testing.expectf(t, strings.has_prefix(text, strings.to_string(sb)), "deltas intact (got %q)", text[:min(len(text), 200)])
	testing.expectf(t, strings.contains(text, fmt.tprintf("%s|", f.home[strings.last_index_byte(f.home[:len(f.home) - 5], '/'):])), "ran in the host checkout (%q)", text[max(0, len(text) - 120):])
	testing.expectf(t, strings.has_suffix(text, "hello there]"), "prompt read from stdin (%q)", text[max(0, len(text) - 60):])
	testing.expect(t, !strings.contains(text, `"type":"user"`), "input is not echoed back")

	// The finished turn's Holder is gone.
	gone := false
	for _ in 0 ..< 100 {
		fis, _ := os.read_directory_by_path(strings.concatenate({f.home, "/.diri-odin-host/s"}, context.temp_allocator), -1, context.temp_allocator)
		socks := 0
		for fi in fis do if strings.has_suffix(fi.name, ".sock") do socks += 1
		if socks == 0 {gone = true; break}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, gone, "holder removed after the turn")
}

@(test)
test_remote_chat_turn_reports_host_cli_error :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_FAIL)
	defer chat_fixture_end()

	d: Daemon
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "hi", "", nil, false)
	testing.expect(t, chat_run(&d, 30_000))
	th := &d.state.threads[0]
	testing.expect(t, !th.running)
	testing.expectf(t, strings.contains(th.last_error, "Not logged in"), "the CLI's own words (got %q)", th.last_error)
}

@(test)
test_remote_chat_thread_target_and_line_cleanup :: proc(t: ^testing.T) {
	obj := json.Object{}
	defer delete(obj)
	obj["host"] = json.String("forge")
	obj["remote_cwd"] = json.String("/home/me/src/app")
	th: Store_Thread
	remote_chat_thread_target(&th, obj, nil)
	testing.expect_value(t, th.host, "forge")
	testing.expect_value(t, th.remote_cwd, "/home/me/src/app")
	// A child of a remote chat runs beside it unless told otherwise.
	child: Store_Thread
	remote_chat_thread_target(&child, json.Object{}, &th)
	testing.expect_value(t, child.host, "forge")
	// Never an ssh option or a shell word.
	bad := json.Object{}
	defer delete(bad)
	bad["host"] = json.String("-oProxyCommand=x")
	evil: Store_Thread
	remote_chat_thread_target(&evil, bad, nil)
	testing.expect_value(t, evil.host, "")
	store_thread_destroy(&th)
	store_thread_destroy(&child)

	// Host fields survive the state file.
	st: Store_State
	store_state_init(&st)
	append(&st.threads, Store_Thread{id = strings.clone("t-1"), host = strings.clone("forge"), remote_cwd = strings.clone("/srv/x"), origin = strings.clone("github.com/a/b")})
	jsb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&jsb, &st)
	back: Store_State
	store_state_init(&back)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(jsb), &back))
	testing.expect_value(t, back.threads[0].host, "forge")
	testing.expect_value(t, back.threads[0].remote_cwd, "/srv/x")
	testing.expect_value(t, back.threads[0].origin, "github.com/a/b")
	store_state_destroy(&st)
	store_state_destroy(&back)

	testing.expect_value(t, remote_chat_clean_line("{\"a\":1}\r"), "{\"a\":1}")
	testing.expect_value(t, remote_chat_clean_line("\x1b]0;t\x07{\"a\":1}"), "{\"a\":1}")
}

@(test)
test_mcp_host_checks_and_list :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir := fmt.tprintf("/tmp/drt%d-mcp", posix.getpid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	g_mcp_hosts_path = fmt.tprintf("%s/hosts.json", dir)
	defer g_mcp_hosts_path = ""
	_ = os.write_entire_file(g_mcp_hosts_path, transmute([]u8)remote_hosts_json([]Remote_Host_Entry{{name = "forge"}, {name = "gpu-box"}}))
	testing.expect_value(t, mcp_remote_check_host("", "claude"), "")
	testing.expect_value(t, mcp_remote_check_host("forge", "chat"), "")
	testing.expect_value(t, mcp_remote_check_host("nope", "chat"), "No host named nope. Hosts: forge, gpu-box.")
	testing.expect_value(t, mcp_remote_check_host("forge", "shell"), "On a host, kind must be chat (got shell).")
	srv := Mcp_Server{sock_path = fmt.tprintf("%s/none.sock", dir)}
	res, is_err := mcp_tool_list_hosts(&srv, {}, context.temp_allocator)
	testing.expect(t, !is_err)
	testing.expect(t, strings.contains(res, `{"name":"forge","chat_sessions":0,"running":0}`))
	testing.expect(t, strings.contains(res, `{"name":"gpu-box"`))
	// A bad host stops the whole batch before anything opens.
	args := json.Object{}
	defer delete(args)
	args["count"] = json.Integer(3)
	args["host"] = json.String("nope")
	res2, err2 := mcp_tool_open_sessions(&srv, args, context.temp_allocator)
	testing.expect(t, err2)
	testing.expect(t, strings.has_prefix(res2, "Session 1: No host named nope."))
	args["count"] = json.Integer(21)
	args["host"] = json.String("forge")
	_, err3 := mcp_tool_open_sessions(&srv, args, context.temp_allocator)
	testing.expect(t, err3)
}

// ── Host facts (remote_stats.odin, host/stats.odin) ──────────────────────────

@(test)
test_remote_host_stats_from_helper :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return
	testing.expect(t, cn.host_minor >= 2)
	remote_conn_push(cn, Remote_Cmd{kind = .Stats})
	remote_conn_wake(cn)
	s: Remote_Stats
	for _ in 0 ..< 200 {
		s = remote_conn_stats(cn)
		if s.have do break
		time.sleep(10 * time.Millisecond)
	}
	if !testing.expect(t, s.have, "stats answered") do return
	testing.expect(t, s.h.cores > 0)
	testing.expect(t, s.h.mem_total > 0)
	testing.expect(t, s.h.disk_total > 0 && s.h.disk_free <= s.h.disk_total)
	testing.expect(t, s.h.uptime_s > 0)
	testing.expect(t, s.rtt_ms >= 0 && s.rtt_ms < 5000)
	testing.expect(t, sync.atomic_load(&cn.last_seen) > 0)
}

@(test)
test_remote_fact_words :: proc(t: ^testing.T) {
	testing.expect_value(t, remote_fmt_bytes(16 << 30), "16.0 GB")
	testing.expect_value(t, remote_fmt_bytes(400 << 30), "400 GB")
	testing.expect_value(t, remote_fmt_bytes(512 << 20), "512 MB")
	testing.expect_value(t, remote_fmt_bytes(4031 << 30), "3.9 TB")
	testing.expect_value(t, remote_fmt_ago(.EN, 30), "just now")
	testing.expect_value(t, remote_fmt_ago(.EN, 7200), "2 h ago")
	testing.expect_value(t, remote_fmt_span(.EN, 86400 * 12), "12 days")
	testing.expect_value(t, remote_fmt_span(.EN, 90000), "1 day")
	testing.expect_value(t, remote_fmt_system("linux", "amd64"), "Linux x86_64")
	testing.expect_value(t, remote_fmt_agents("claude 2.1.332\ncodex 0.154.0\n"), "claude 2.1.332, codex 0.154.0")
	// last_seen survives hosts.json.
	hs := remote_parse_hosts(transmute([]u8)remote_hosts_json([]Remote_Host_Entry{{name = "forge", added = 1, last_seen = 1700000000}}), context.temp_allocator)
	testing.expect_value(t, hs[0].last_seen, i64(1700000000))
}

@(private = "file")
FAKE_CLAUDE_ASK :: `#!/bin/sh
# Fake agent CLI asking AskUserQuestion over the stdio control protocol (ask_user.odin).
IFS= read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-ask"}'
echo '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Pick a color?","header":"Color","options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}],"multiSelect":false}]},"tool_use_id":"toolu_1"}}'
IFS= read -r answer
printf '%s\n' "$answer" > "$HOME/answer.json"
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Blue it is."}]},"session_id":"sess-ask"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Blue it is.","session_id":"sess-ask"}'
cat > /dev/null
`

// An AskUserQuestion from Claude on a host raises the same card and takes the same answer.
@(test)
test_remote_chat_ask_user_round_trip :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_ASK)
	defer chat_fixture_end()

	d: Daemon
	d.listen_fd = -1
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "ask me", "", nil, false)
	if !testing.expect_value(t, len(d.jobs), 1) do return
	asked := false
	for _ in 0 ..< 1500 {
		daemon_poll_jobs(&d)
		if pending_ask_active(&d.state.threads[0].pending_ask) {asked = true; break}
		time.sleep(10 * time.Millisecond)
	}
	if !testing.expect(t, asked, "question arrives from the host") do return
	pa := &d.state.threads[0].pending_ask
	testing.expect_value(t, pa.id, "req-1")
	testing.expect_value(t, pa.questions[0].options[1].label, "Blue")
	testing.expect(t, len(d.jobs) == 1, "turn waits for the person")

	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"t-remote","id":"req-1","answers":["Blue"]}`)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask), "answer clears the card")
	testing.expect(t, chat_run(&d, 30_000), "turn finishes after the answer")

	ans, _ := os.read_entire_file_from_path(strings.concatenate({f.home, "/answer.json"}, context.temp_allocator), context.temp_allocator)
	testing.expectf(t, strings.contains(string(ans), `"answers":{"Pick a color?":"Blue"}`), "answer reached the host CLI (%q)", string(ans))
	th := &d.state.threads[0]
	testing.expect(t, !th.running)
	testing.expectf(t, len(th.last_error) == 0, "clean exit after result (got %q)", th.last_error)
	testing.expect_value(t, th.messages[1].text, "Blue it is.")
	testing.expect_value(t, len(th.messages[1].asked), 1)
	testing.expect_value(t, th.claude_sid, "sess-ask")
}

// ── Session endings are reported, never written into the terminal (term_end.odin) ─────────────

@(private = "file")
wait_exit :: proc(cn: ^Remote_Conn, sid: string, ms: int) -> (e: Remote_Exit, ok: bool) {
	for _ in 0 ..< ms / 20 {
		sync.mutex_lock(&cn.mu)
		for x, i in cn.exits do if x.sid == sid {
			e = x
			ordered_remove(&cn.exits, i)
			ok = true
			break
		}
		sync.mutex_unlock(&cn.mu)
		if ok do return
		time.sleep(20 * time.Millisecond)
	}
	return
}

@(test)
test_remote_terminal_end_reported_not_printed :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	g_remote_cfg.ping_ms = 200
	g_remote_cfg.dead_ms = 1500
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return

	// A session the host does not have: Gone, and the pane's stream stays clean.
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone("dddd00000001"), mux_fd = sv[1], cols = 80, rows = 24})
	e, got := wait_exit(cn, "dddd00000001", 15_000)
	if testing.expect(t, got) {
		testing.expect_value(t, e.cause, Remote_End_Cause.Gone)
		delete(e.sid); delete(e.msg)
	}
	acc: [dynamic]u8
	defer delete(acc)
	_ = read_until(sv[0], &acc, "\x00never", 500)
	testing.expect(t, !strings.contains(string(acc[:]), "[diri]"))
	posix.close(sv[0])

	// A shell that exits with an error: Exited with its code, nothing printed after its output.
	sid := "dddd00000002"
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = spawn_frame(sid, {"/bin/sh", "-c", "echo bye; sleep 0.3; exit 3"})})
	sv2: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv2)
	remote_fd_flags(sv2[0], true)
	remote_fd_flags(sv2[1], true)
	remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv2[1], cols = 80, rows = 24})
	e2, got2 := wait_exit(cn, sid, 15_000)
	if testing.expect(t, got2) {
		testing.expect_value(t, e2.cause, Remote_End_Cause.Exited)
		testing.expect_value(t, e2.code, i32(3))
		act, kind := term_end_decide(.Shell, true, e2.cause, e2.code, 5)
		testing.expect_value(t, act, Term_End_Action.Keep)
		testing.expect_value(t, kind, Term_End_Kind.Remote_Ended)
		delete(e2.sid); delete(e2.msg)
	}
	acc2: [dynamic]u8
	defer delete(acc2)
	testing.expect(t, read_until(sv2[0], &acc2, "bye", 5_000))
	_ = read_until(sv2[0], &acc2, "\x00never", 500)
	testing.expect(t, !strings.contains(string(acc2[:]), "[diri]"))
	testing.expect(t, !strings.contains(string(acc2[:]), "Exited with code"))
	// The stream ends too: the phone has no other way to learn the program is over (phone_term.odin).
	testing.expect(t, rt_eof(sv2[0], 5_000), "the terminal's stream ends with its program")
	posix.close(sv2[0])
}

// The daemon dies mid-turn (killed, crashed): the Holder on the host keeps the agent running. The
// next daemon picks the turn up from remote-turns.json, replays the stream from byte 0 and ends
// with the whole reply, not "interrupted" (remote_chat_adopt.odin).
@(test)
test_remote_chat_turn_survives_daemon_restart :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_OK)
	defer chat_fixture_end()
	state_path := strings.concatenate({f.root, "/state.json"}, context.temp_allocator)
	turns_path := remote_turns_path(state_path)
	g_rturns_sig = 0
	defer g_rturns_sig = 0

	// First daemon: starts the turn, then dies a third of the way through the reply.
	d1: Daemon
	chat_daemon(&d1, &f)
	d1.state_path = state_path
	daemon_launch_thread_turn(&d1, 0, model_spec_by_id("claude-opus-5-5"), "hello there", "", nil, false)
	if !testing.expect_value(t, len(d1.jobs), 1) do return
	rsid := strings.clone(d1.jobs[0].remote_sid, context.temp_allocator)
	cut := false
	for _ in 0 ..< 3000 {
		daemon_poll_jobs(&d1)
		if strings.contains(d1.state.threads[0].messages[1].text, "w100 ") {cut = true; break}
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, cut, "the reply was streaming")
	testing.expect(t, os.exists(turns_path), "the running turn is on disk")
	daemon_save_state(&d1) // what the dead daemon last wrote: a partial reply
	remote_chat_shutdown()  // the process is gone: its ssh link goes, the Holder stays
	for &j in d1.jobs {
		if j.stdout_fd >= 0 do diri_fd_close(j.stdout_fd)
		if j.stdin_fd > 0 do diri_fd_close(j.stdin_fd)
		j.stdout_fd, j.stdin_fd = -1, -1
		daemon_job_destroy(&j)
	}
	delete(d1.jobs)
	store_state_destroy(&d1.state)
	g_rturns_sig = 0

	// Second daemon: same state file.
	d2: Daemon
	store_state_init(&d2.state)
	defer store_state_destroy(&d2.state)
	d2.state_path = state_path
	store_state_load(state_path, &d2.state)
	testing.expect_value(t, remote_turns_adopt(&d2), 1)
	if !testing.expect_value(t, len(d2.jobs), 1) do return
	testing.expect_value(t, d2.jobs[0].remote_sid, rsid) // the same Holder, not a new run
	testing.expect(t, d2.state.threads[0].running)
	testing.expect(t, chat_run(&d2, 30_000), "adopted turn finished")

	th := &d2.state.threads[0]
	testing.expect(t, !th.running)
	testing.expectf(t, len(th.last_error) == 0, "no error (got %q)", th.last_error)
	testing.expect_value(t, len(th.messages), 2)
	text := th.messages[1].text
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 300 do fmt.sbprintf(&sb, "w%d ", i)
	testing.expectf(t, strings.has_prefix(text, strings.to_string(sb)), "every delta once (got %q)", text[:min(len(text), 200)])
	testing.expectf(t, strings.has_suffix(text, "hello there]"), "whole reply (%q)", text[max(0, len(text) - 60):])
	testing.expect_value(t, th.claude_sid, "sess-remote-1")
	testing.expect(t, !os.exists(turns_path), "nothing left to pick up")

	// A record whose Holder is gone ends with the host's error instead of hanging.
	rec := strings.concatenate({`{"version":1,"turns":[{"tid":"t-remote","host":"fixture","sid":"0000000dead1","ajid":"`, th.messages[1].jid,
		`","model":"claude-opus-5-5","provider":"claude","msg":1,"started":1,"stdin":true}]}`}, context.temp_allocator)
	_ = os.write_entire_file(turns_path, transmute([]u8)rec)
	testing.expect_value(t, remote_turns_adopt(&d2), 1)
	testing.expect(t, chat_run(&d2, 30_000), "a missing Holder ends the turn")
	testing.expectf(t, strings.contains(th.last_error, "session"), "host's error (got %q)", th.last_error)
	testing.expect(t, !th.running)
}

// A Diri 1.0 session on another machine, opened here: the host resumes it, its exit leaves the login
// shell, and opening it again finds the one that runs instead of starting a second.
@(test)
test_remote_diri1_session_starts_once :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, wait_state(cn, .Online, 30_000)) do return
	agent := fmt.tprintf("%s/agent", f.home)
	_ = os.write_entire_file(agent, transmute([]u8)string("#!/bin/sh\necho x >>\"$HOME/starts\"\necho \"agent in $(pwd) got $*\"\nread line\n"))
	posix.chmod(strings.clone_to_cstring(agent, context.temp_allocator), posix.S_IRWXU)
	rec := Remote_Record{
		sid = d1_term_id(d1_sid_hash("s-remote")), host = "fixture", agent = .Codex, cwd = f.home, title = "x",
		d1 = fmt.tprintf(`{{"sid":"s-remote","bin":"%s","resume":"th-1"}}`, agent),
	}
	testing.expect(t, rp.valid_sid(rec.sid))
	open :: proc(cn: ^Remote_Conn, rec: ^Remote_Record) -> posix.FD {
		sv: [2]posix.FD
		posix.socketpair(.UNIX, .STREAM, .IP, &sv)
		remote_fd_flags(sv[0], true)
		remote_fd_flags(sv[1], true)
		d1_remote_start(cn, rec)
		remote_conn_push(cn, Remote_Cmd{kind = .Attach, sid = strings.clone(rec.sid), mux_fd = sv[1], cols = 200, rows = 24})
		return sv[0]
	}
	a1, a2: [dynamic]u8
	defer delete(a1)
	defer delete(a2)
	fd := open(cn, &rec)
	testing.expectf(t, read_until(fd, &a1, "got resume th-1", 15_000), "%s", string(a1[:]))
	posix.close(fd)
	fd = open(cn, &rec)
	testing.expectf(t, read_until(fd, &a2, "got resume th-1", 15_000), "%s", string(a2[:]))
	n, _ := os.read_entire_file_from_path(fmt.tprintf("%s/starts", f.home), context.temp_allocator)
	testing.expect_value(t, len(n), 2) // one line
	// The agent quits: the same terminal goes on as a shell.
	nl := "\necho still-$((40+2))\n"
	posix.write(fd, raw_data(nl), 1)
	time.sleep(1500 * time.Millisecond)
	posix.write(fd, raw_data(nl), len(nl))
	testing.expectf(t, read_until(fd, &a2, "still-42", 15_000), "%s", string(a2[:]))
	posix.close(fd)
}

@(private = "file")
chat_whole_reply :: proc(t: ^testing.T, th: ^Store_Thread) {
	sb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 300 do fmt.sbprintf(&sb, "w%d ", i)
	text := th.messages[1].text
	testing.expectf(t, strings.has_prefix(text, strings.to_string(sb)), "every delta once (got %q)", text[:min(len(text), 200)])
	testing.expectf(t, strings.has_suffix(text, "hello there]"), "whole reply (%q)", text[max(0, len(text) - 60):])
}

// The connection is away for longer than Diri waits for a host: the agent goes on there, the chat
// says so, and the reply is whole once it is back. Then the daemon restarts in the middle of one.
@(test)
test_remote_chat_turn_survives_a_long_outage :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_OK)
	defer chat_fixture_end()
	g_remote_cfg.ping_ms = 200
	g_remote_cfg.dead_ms = 1500
	g_remote_cfg.backoff_base_ms = 50
	g_remote_cfg.backoff_cap_ms = 100
	g_remote_cfg.offline_s = 1
	ssh := g_remote_cfg.ssh_path

	d: Daemon
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "hello there", "", nil, false)
	th := &d.state.threads[0]
	for _ in 0 ..< 1000 {
		daemon_poll_jobs(&d)
		if strings.contains(th.messages[1].text, "w60 ") do break
		time.sleep(10 * time.Millisecond)
	}
	if !testing.expect(t, len(d.jobs) == 1 && len(g_rchat) == 1, "streaming") do return
	g_remote_cfg.ssh_path = "/usr/bin/false" // no way back
	if pid := g_rchat[0].cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
	_ = chat_run(&d, 3500)
	if !testing.expect_value(t, len(d.jobs), 1) do return
	testing.expectf(t, th.running && strings.contains(th.last_error, "can't be reached"), "it says why nothing moves (%q)", th.last_error)
	testing.expect(t, strings.contains(th.messages[1].text, "w60 "), "what it said stays")

	// The daemon restarts while the host is away: the reply is still there.
	path := strings.concatenate({f.root, "/state.json"}, context.temp_allocator)
	d.state_path = path
	defer d.state_path = ""
	defer g_rturns_sig = 0
	g_rturns_sig = 0
	remote_turns_sync(&d)
	remote_chat_shutdown()
	for &j in d.jobs {
		if j.stdout_fd >= 0 do diri_fd_close(j.stdout_fd)
		if j.stdin_fd > 0 do diri_fd_close(j.stdin_fd)
		j.stdout_fd, j.stdin_fd = -1, -1
		daemon_job_destroy(&j)
	}
	clear(&d.jobs)
	testing.expect_value(t, remote_turns_adopt(&d), 1)
	_ = chat_run(&d, 2500)
	testing.expect(t, len(d.jobs) == 1 && strings.contains(th.messages[1].text, "w60 "), "still there after a restart")

	g_remote_cfg.ssh_path = ssh
	testing.expect(t, chat_run(&d, 30_000), "back")
	testing.expectf(t, !th.running && len(th.last_error) == 0, "no error left (%q)", th.last_error)
	chat_whole_reply(t, th)
}

// Says one word, waits, then more than the host keeps, then the rest.
@(private = "file")
FAKE_CLAUDE_BIG :: `#!/bin/sh
IFS= read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-big"}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"w60 "}}}'
sleep 1
awk 'BEGIN{for(i=0;i<9000;i++) printf "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"x%d \"}}}\n",i}'
sleep 3
echo '{"type":"result","subtype":"success","is_error":false,"result":"the whole answer","session_id":"sess-big"}'
cat > /dev/null
`

// More was said during the outage than the host keeps (512 KB): the chat says that some is missing.
@(test)
test_remote_chat_says_when_some_is_missing :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_BIG)
	defer chat_fixture_end()
	g_remote_cfg.backoff_base_ms = 50
	g_remote_cfg.backoff_cap_ms = 100
	ssh := g_remote_cfg.ssh_path
	d: Daemon
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "hi", "", nil, false)
	th := &d.state.threads[0]
	for _ in 0 ..< 1000 {
		daemon_poll_jobs(&d)
		if strings.contains(th.messages[1].text, "w60 ") do break
		time.sleep(5 * time.Millisecond)
	}
	if !testing.expect(t, len(d.jobs) == 1 && len(g_rchat) == 1, "streaming") do return
	g_remote_cfg.ssh_path = "/usr/bin/false"
	if pid := g_rchat[0].cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
	_ = chat_run(&d, 2500)
	g_remote_cfg.ssh_path = ssh
	testing.expect(t, chat_run(&d, 30_000), "back")
	said := 0
	for step in th.messages[1].steps do if strings.contains(step, "missing") do said += 1
	testing.expect_value(t, said, 1)
	testing.expect_value(t, th.messages[1].text, "the whole answer")
	testing.expectf(t, len(th.last_error) == 0, "%q", th.last_error)
}

@(private = "file")
holders_left :: proc(f: ^Fixture) -> (n: int) {
	fis, _ := os.read_directory_by_path(strings.concatenate({f.home, "/.diri-odin-host/s"}, context.temp_allocator), -1, context.temp_allocator)
	for fi in fis do if strings.has_suffix(fi.name, ".sock") do n += 1
	return
}

// Stopped while the host is away: the chat is over at once, and the agent there is told when the
// host is back, by the next daemon if this one is gone.
@(test)
test_remote_chat_stop_reaches_a_host_that_was_away :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	chat_fixture(&f, FAKE_CLAUDE_FOREVER)
	defer chat_fixture_end()
	g_remote_cfg.backoff_base_ms = 50
	g_remote_cfg.backoff_cap_ms = 100
	g_remote_cfg.offline_s = 1
	ssh := g_remote_cfg.ssh_path
	d: Daemon
	chat_daemon(&d, &f)
	defer store_state_destroy(&d.state)
	d.state_path = strings.concatenate({f.root, "/state.json"}, context.temp_allocator)
	defer d.state_path = ""
	defer g_rturns_sig = 0
	g_rturns_sig = 0
	daemon_launch_thread_turn(&d, 0, model_spec_by_id("claude-opus-5-5"), "hi", "", nil, false)
	th := &d.state.threads[0]
	for _ in 0 ..< 1000 {
		daemon_poll_jobs(&d)
		if strings.contains(th.messages[1].text, "w60 ") do break
		time.sleep(5 * time.Millisecond)
	}
	if !testing.expect(t, len(d.jobs) == 1 && len(g_rchat) == 1, "streaming") do return
	testing.expect_value(t, holders_left(&f), 1)
	g_remote_cfg.ssh_path = "/usr/bin/false"
	if pid := g_rchat[0].cn.ssh_pid; pid > 1 do posix.kill(-pid, .SIGKILL)
	_ = chat_run(&d, 2500)
	testing.expectf(t, strings.contains(th.last_error, "can't be reached"), "%q", th.last_error)
	daemon_stop_thread(&d, "t-remote")
	testing.expect(t, chat_run(&d, 2000), "over at once")
	testing.expectf(t, !th.running && len(th.last_error) == 0, "nothing left of the note (%q)", th.last_error)
	remote_kills_tick(d.state_path)
	testing.expect_value(t, len(g_rkills), 1)

	remote_chat_shutdown() // the daemon is gone
	remote_kills_destroy()
	g_remote_cfg.ssh_path = ssh
	remote_kills_boot(d.state_path)
	testing.expect_value(t, len(g_rkills), 1)
	for _ in 0 ..< 1000 {
		remote_chat_gc(d.jobs[:])
		remote_kills_tick(d.state_path)
		if len(g_rkills) == 0 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, len(g_rkills), 0)
	testing.expect_value(t, holders_left(&f), 0)
}

@(private = "file")
FAKE_CLAUDE_FOREVER :: `#!/bin/sh
IFS= read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-x"}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"w60 "}}}'
sleep 120
`

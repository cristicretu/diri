package diri

// Reconnect policy and host de-duplication (remote_conn.odin connection policy,
// remote_hosts_dedupe.odin). A fake `ssh` counts every connection it is asked for, answers
// `ssh -G` from the name alone, and otherwise runs the command locally under a fixture HOME, so the
// real bootstrap script and the real helper (build/host) run against a throwaway directory.

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"
import rp "../rproto"

@(private = "file")
STORM_SSH :: `#!/bin/sh
d="$(dirname "$0")"
if [ "$1" = "-G" ]; then
  shift; [ "$1" = "--" ] && shift
  case "$1" in
    *@*) u="${1%@*}"; h="${1#*@}" ;;
    *) u="cristi"; h="$1" ;;
  esac
  echo "user $u"; echo "hostname $h"; echo "port 22"; echo "serveraliveinterval 0"
  exit 0
fi
echo c >> "$d/spawns"
case "$*" in *EncodedCommand*) echo e >> "$d/encoded" ;; esac
while [ $# -gt 0 ]; do
  case "$1" in
    -o|-p|-l|-i|-F|-J) shift 2 ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done
[ -f "$d/oldserver" ] && cat "$d/oldserver" >&2
host="$1"; shift
case "$host" in
  hush*) exit 255 ;;
  slow*) sleep 0.2; echo "me@$host: Permission denied (publickey)." >&2; exit 255 ;;
  stranger*) printf 'No ED25519 host key is known for %s and you have requested strict checking.\r\nHost key verification failed.\r\n' "$host" >&2; exit 255 ;;
  changed*) printf '@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\nHost key verification failed.\r\n' >&2; exit 255 ;;
  full*) case "$*" in
      *DIRI-INSTALLED*) echo "cat: write error: No space left on device" >&2; exit 1 ;;
    esac ;;
  unreachable*) echo "ssh: connect to host $host port 22: Connection refused" >&2; exit 255 ;;
  sleeping*) [ -f "$d/awake" ] || { echo "ssh: connect to host $host port 22: Host is down" >&2; exit 255; } ;;
  hangs*) if [ -f "$d/hang" ]; then rm "$d/hang"; exec sleep 60; fi ;;
  refuses*) echo "me@$host: Permission denied (publickey)." >&2; exit 255 ;;
  grumpy*) echo "This account is currently not available." >&2; exit 1 ;;
  win*) # cmd.exe answers; what PowerShell would do is done here
    bin="$HOME/.diri-odin-host/bin"
    case "$*" in
      "sh -c"*)
        case "$host" in
          wingit*) echo "DIRI-NEED MINGW64_NT-10.0-26100 x86_64"; exit 0 ;;
          winsplit*) # cmd.exe cuts the script at its | signs; Git's sh gets the first piece
            printf "/usr/bin/bash: -c: line 2: unexpected EOF while looking for matching \140)'\nThe system cannot find the path specified.\n" >&2; exit 255 ;;
        esac
        echo "'sh' is not recognized as an internal or external command," >&2; exit 1 ;;
      *EncodedCommand*)
        s=$(printf %s "${*##* }" | base64 -d | tr -d '\000')
        val() { printf '%s' "$s" | tr '\r;' '\n\n' | sed -n "s/.*$1.*/\\1/p" | head -1; }
        case "$s" in
          *DIRI-INSTALLED*)
            echo i >> "$d/installs"
            n=$(val '\$n=\([0-9]*\)'); want=$(val "sum \$t) -eq '\([0-9a-f]*\)'"); b=$(val 'diri-odin-host-\([0-9a-f]*\)\.exe')
            mkdir -p "$bin"; head -c "$n" > "$bin/t"
            if [ "$(shasum -a 256 "$bin/t" | cut -c1-64)" = "$want" ]; then chmod 700 "$bin/t"; mv "$bin/t" "$bin/diri-odin-host-$b.exe"; echo DIRI-INSTALLED; else echo DIRI-BADSUM; fi ;;
          *DIRI-WIN*)
            b=$(val 'diri-odin-host-\([0-9a-f]*\)'); r=0; [ -x "$bin/diri-odin-host-$b.exe" ] && r=1
            sh=cmd.exe; case "$host" in winps*) sh='C:\Program Files\PowerShell\7\pwsh.exe' ;; esac
            echo "a line of noise"
            echo "DIRI-WIN AMD64 $r $(printf %s "$sh" | base64) $(printf %s "C:\Users\a b\.diri-odin-host\bin\diri-odin-host-$b.exe" | base64 | tr -d '\n')" ;;
        esac
        exit 0 ;;
      *"serve ready")
        f="$bin/$(printf %s "$*" | sed 's/.*[\\/]\(diri-odin-host-[0-9a-f]*\.exe\).*/\1/')"
        [ -x "$f" ] || { echo "The system cannot find the path specified." >&2; exit 1; }
        exec "$f" serve ready ;;
    esac
    exit 1 ;;
esac
case "$*" in
  *DIRI-INSTALLED*)
    if [ -f "$d/tamper" ]; then
      out=$(/bin/sh -c "$*"); r=$?
      for f in "$HOME"/.diri-odin-host/bin/diri-odin-host-*; do printf x >> "$f"; done
      echo "$out"
      exit $r
    fi ;;
esac
exec /bin/sh -c "$*"
`

@(private = "file")
Storm_Fixture :: struct {
	root: string,
	home: string,
}

@(private = "file")
storm_counter: int

@(private = "file")
storm_make :: proc(t: ^testing.T) -> (f: Storm_Fixture, ok: bool) {
	context.allocator = runtime.heap_allocator()
	diri_posix_ignore_sigpipe() // as the app does: an ssh that ends early leaves an upload with nobody to read it
	sync.mutex_lock(&g_fixture_mu)
	defer if !ok do sync.mutex_unlock(&g_fixture_mu)
	cwd, _ := os.get_working_directory(context.temp_allocator)
	man := ""
	for cand in ([]string{"build/host/manifest.tsv", "../build/host/manifest.tsv", "diri-odin/build/host/manifest.tsv"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(p) {
			man = p
			break
		}
	}
	if len(man) == 0 {
		testing.fail_now(t, "build/host/manifest.tsv missing: run diri-odin/host/build.sh (or ./build.sh)")
	}
	src := man[:strings.last_index_byte(man, '/')]
	data, _ := os.read_entire_file_from_path(man, context.temp_allocator)
	build, sha, bin := "", "", ""
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		fs := strings.split(line, "\t", context.temp_allocator)
		if len(fs) == 4 && fs[0] == "darwin-arm64" {
			build, sha, bin = fs[1], fs[2], strings.concatenate({src, "/", fs[3]}, context.temp_allocator)
		}
	}
	if len(bin) == 0 {
		testing.fail_now(t, "no darwin-arm64 helper in the manifest")
	}
	storm_counter += 1
	// Short root: holder socket paths must fit in 104 bytes.
	f.root = fmt.aprintf("/tmp/dst%d-%d", posix.getpid(), storm_counter)
	_ = os.remove_all(f.root)
	f.home = strings.concatenate({f.root, "/home"})
	art := strings.concatenate({f.root, "/art"}, context.temp_allocator)
	_ = os.make_directory_all(f.home)
	_ = os.make_directory_all(art)
	helper, _ := os.read_entire_file_from_path(bin, context.temp_allocator)
	_ = os.write_entire_file(strings.concatenate({art, "/diri-odin-host-darwin-arm64"}, context.temp_allocator), helper)
	_ = os.write_entire_file(strings.concatenate({art, "/manifest.tsv"}, context.temp_allocator),
		transmute([]u8)fmt.tprintf("darwin-arm64\t%s\t%s\tdiri-odin-host-darwin-arm64\nwindows-amd64\t%s\t%s\tdiri-odin-host-darwin-arm64\n", build, sha, build, sha)) // the fake Windows host runs it too
	ssh := strings.concatenate({f.root, "/ssh"}, context.temp_allocator)
	_ = os.write_entire_file(ssh, transmute([]u8)string(STORM_SSH))
	posix.chmod(strings.clone_to_cstring(ssh, context.temp_allocator), posix.S_IRWXU)
	g_remote_cfg = Remote_Config{
		ssh_path        = strings.clone(ssh),
		artifact_dir    = strings.clone(art),
		extra_env       = make([]string, 2),
		backoff_base_ms = 40,
		backoff_cap_ms  = 320,
		stable_ms       = 30_000,
		idle_ms         = 400,
	}
	g_remote_cfg.extra_env[0] = strings.concatenate({"HOME=", f.home})
	g_remote_cfg.extra_env[1] = fmt.aprintf("DIRI_HOST_TEST_OWNER=%d", posix.getpid())
	return f, true
}

@(private = "file")
storm_destroy :: proc(f: ^Storm_Fixture) {
	context.allocator = runtime.heap_allocator()
	// End every holder started under the fixture HOME.
	sdir := strings.concatenate({f.home, "/.diri-odin-host/s"}, context.temp_allocator)
	if fis, err := os.read_directory_by_path(sdir, -1, context.temp_allocator); err == nil {
		for fi in fis {
			if !strings.has_suffix(fi.name, ".sock") do continue
			fd := diri_uds_connect(strings.clone_to_cstring(strings.concatenate({sdir, "/", fi.name}, context.temp_allocator), context.temp_allocator))
			if fd < 0 do continue
			buf: [dynamic]u8
			rp.write_sid(&buf, .Kill, fi.name[:len(fi.name) - 5])
			diri_fd_write_all(fd, raw_data(buf[:]), i32(len(buf)))
			delete(buf)
			time.sleep(20 * time.Millisecond)
			diri_fd_close(fd)
		}
	}
	_ = os.remove_all(f.root)
	delete(f.root)
	delete(f.home)
	for e in g_remote_cfg.extra_env do delete(e)
	delete(g_remote_cfg.extra_env)
	delete(g_remote_cfg.ssh_path)
	delete(g_remote_cfg.artifact_dir)
	g_remote_cfg = {}
	sync.mutex_unlock(&g_fixture_mu)
}

// How many connections the fake ssh was asked for (not counting `ssh -G`).
@(private = "file")
storm_spawns :: proc(f: ^Storm_Fixture) -> int {
	data, err := os.read_entire_file_from_path(strings.concatenate({f.root, "/spawns"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return 0
	return strings.count(string(data), "\n")
}

@(private = "file")
storm_wait :: proc(cn: ^Remote_Conn, want: Remote_Host_State, ms: int) -> bool {
	for _ in 0 ..< ms / 10 {
		if remote_conn_state(cn) == want do return true
		time.sleep(10 * time.Millisecond)
	}
	return remote_conn_state(cn) == want
}

// ── Pure rules ───────────────────────────────────────────────────────────────

@(test)
test_remote_backoff_schedule_and_dead_rule :: proc(t: ^testing.T) {
	saved := g_remote_cfg
	defer g_remote_cfg = saved
	g_remote_cfg = {}
	// 2 s, 4 s, 8 s ... capped at 5 min, each within ±20 %.
	want := []int{2000, 4000, 8000, 16000, 32000, 64000, 128000, 256000, 300000, 300000}
	for w, i in want {
		for _ in 0 ..< 50 {
			d := remote_backoff_ms(i + 1)
			testing.expectf(t, d >= w - w / 5 && d <= w + w / 5, "attempt %d: %d ms, want %d ±20%%", i + 2, d, w)
		}
	}
	testing.expect(t, remote_backoff_ms(1000) <= 360_000)

	now := time.tick_now()
	ago :: proc(now: time.Tick, ms: int) -> time.Tick {return time.tick_add(now, -time.Duration(ms) * time.Millisecond)}
	// No ping out: never dead, however long the silence (an idle link that just woke up).
	testing.expect(t, !remote_link_dead({}, ago(now, 600_000), now, 5000, 12000))
	// A ping out for 3 s: still waiting.
	testing.expect(t, !remote_link_dead(ago(now, 3000), ago(now, 13000), now, 5000, 12000))
	// A ping unanswered for 7 s and nothing for 12 s: dead.
	testing.expect(t, remote_link_dead(ago(now, 7000), ago(now, 12000), now, 5000, 12000))
	// Frames still arriving: alive.
	testing.expect(t, !remote_link_dead(ago(now, 8000), ago(now, 100), now, 5000, 12000))
	// A loop turn 60 s after the last one: the process was suspended.
	testing.expect(t, remote_link_was_suspended(ago(now, 60_000), now, 5000))
	testing.expect(t, !remote_link_was_suspended(ago(now, 5001), now, 5000))
}

// ── A failing host backs off to the cap; only a user action cuts it short ────

@(test)
test_remote_failing_host_backs_off_to_cap :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)

	cn := remote_conn_start("unreachable-host")
	at := make([dynamic]time.Tick, context.temp_allocator)
	seen := 0
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 3000 {
		if n := cn.stat_connects; n != seen {
			for _ in seen ..< n do append(&at, time.tick_now())
			seen = n
		}
		// Commands that are not user actions never skip the wait (the old loop retried on each).
		if len(at) == 6 do for _ in 0 ..< 20 do remote_conn_push(cn, Remote_Cmd{kind = .List})
		time.sleep(2 * time.Millisecond)
	}
	// 40, 80, 160, 320, 320 ... ms (±20 %): about a dozen tries in 3 s, never a storm.
	testing.expectf(t, len(at) >= 6 && len(at) <= 14, "attempts in 3 s: %d", len(at))
	for i in 1 ..< len(at) {
		gap := time.duration_milliseconds(time.tick_diff(at[i - 1], at[i]))
		lo := f64(min(320, 40 << uint(i - 1))) * 0.8 - 5
		testing.expectf(t, gap >= lo, "gap before attempt %d: %.0f ms, want >= %.0f", i + 1, gap, lo)
	}
	if len(at) >= 2 {
		last := time.duration_milliseconds(time.tick_diff(at[len(at) - 2], at[len(at) - 1]))
		testing.expectf(t, last <= 320 * 1.2 + 120, "capped: last gap %.0f ms", last)
	}
	// Persistent failure is said, with ssh's own words.
	testing.expect_value(t, remote_conn_state(cn), Remote_Host_State.Offline)
	testing.expect(t, strings.contains(remote_conn_err(cn), "Connection refused"))

	// A user action retries at once.
	g_remote_cfg.backoff_base_ms = 5000
	g_remote_cfg.backoff_cap_ms = 5000
	time.sleep(450 * time.Millisecond) // let the 320 ms wait run out once more, then the long one starts
	before := cn.stat_connects
	time.sleep(100 * time.Millisecond)
	testing.expect_value(t, cn.stat_connects, before) // in the 5 s back-off now
	remote_conn_kick(cn)
	t0 := time.tick_now()
	for cn.stat_connects == before && time.duration_milliseconds(time.tick_since(t0)) < 2000 do time.sleep(5 * time.Millisecond)
	testing.expectf(t, cn.stat_connects > before, "kick retried at once (%.0f ms)", time.duration_milliseconds(time.tick_since(t0)))
	remote_conn_stop(cn)
	testing.expect_value(t, storm_spawns(&f), before + 1)
}

// ── Lazy links: zero ssh while idle, connect on demand, drop when done ───────

@(test)
test_remote_lazy_link_idle_spawns_nothing :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)

	// Two configured hosts, nothing open: no ssh at all.
	a := remote_conn_start("fixture", lazy = true)
	b := remote_conn_start("unreachable-box", lazy = true)
	time.sleep(1200 * time.Millisecond)
	testing.expect_value(t, storm_spawns(&f), 0)
	testing.expect_value(t, remote_conn_state(a), Remote_Host_State.Idle)
	testing.expect_value(t, remote_conn_state(b), Remote_Host_State.Idle)
	remote_conn_stop(b)

	// Opening a session connects; closing its terminal lets the link go after idle_ms.
	sv: [2]posix.FD
	posix.socketpair(.UNIX, .STREAM, .IP, &sv)
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	remote_conn_push(a, Remote_Cmd{kind = .Attach, sid = strings.clone("bbbb00000001"), mux_fd = sv[1], cols = 80, rows = 24})
	remote_conn_kick(a)
	if !testing.expectf(t, storm_wait(a, .Online, 30_000), "online on demand (err=%s)", remote_conn_err(a)) {
		posix.close(sv[0])
		remote_conn_stop(a)
		return
	}
	n := storm_spawns(&f)
	testing.expect(t, n >= 1)
	posix.close(sv[0]) // the tab closed
	testing.expect(t, storm_wait(a, .Idle, 5_000))
	testing.expect_value(t, a.stat_idle_drops, 1)
	testing.expect_value(t, int(a.ssh_pid), 0) // the ssh is gone, not just quiet
	time.sleep(1000 * time.Millisecond)
	testing.expect_value(t, storm_spawns(&f), n) // and nothing reconnects it

	// A hold (Settings › Hosts open) connects for as long as it lasts.
	remote_conn_hold(a, 300)
	testing.expect(t, storm_wait(a, .Online, 30_000))
	testing.expect(t, storm_wait(a, .Idle, 5_000))
	remote_conn_stop(a)
}

// ── The helper's hash keeps failing after an upload: report it, back off, recover ──

@(test)
test_remote_hash_mismatch_reports_then_recovers :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	tamper := strings.concatenate({f.root, "/tamper"}, context.temp_allocator)
	_ = os.write_entire_file(tamper, []u8{})

	cn := remote_conn_start("fixture")
	got := false
	for _ in 0 ..< 1500 {
		if strings.contains(remote_conn_err(cn), "did not take effect") {
			got = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expectf(t, got, "the failed install is reported (err=%s state=%v connects=%d uploads=%d spawns=%d)", remote_conn_err(cn), remote_conn_state(cn), cn.stat_connects, cn.stat_uploads, storm_spawns(&f))
	// Three tries per attempt at most (probe, upload, probe, upload, probe), then the back-off.
	testing.expect(t, cn.stat_uploads <= 2 * max(1, cn.fails) + 2)
	testing.expect(t, storm_wait(cn, .Offline, 10_000))

	// The host is fixed (here: the tampering stops); the next user action connects.
	_ = os.remove(tamper)
	remote_conn_kick(cn)
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "recovered (err=%s)", remote_conn_err(cn))
	remote_conn_stop(cn)
}

// ── The computer woke or joined a network (remote_look.odin) ─────────────────

@(test)
test_remote_look_cuts_the_wait_short :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	g_remote_cfg.backoff_base_ms = 60_000
	g_remote_cfg.backoff_cap_ms = 60_000

	cn := remote_conn_start("sleeping-pc")
	lazy := remote_conn_start("fixture", lazy = true)
	defer remote_conn_stop(lazy)
	for _ in 0 ..< 500 {
		if cn.fails == 1 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, cn.fails, 1) // a minute to go
	_ = os.write_entire_file(strings.concatenate({f.root, "/awake"}, context.temp_allocator), []u8{})
	remote_conn_look(cn)
	remote_conn_look(lazy)
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "tried again at once (err=%s)", remote_conn_err(cn))
	testing.expect_value(t, remote_conn_state(lazy), Remote_Host_State.Idle)
	testing.expect_value(t, lazy.stat_connects, 0)

	// The link is good: looking again changes nothing.
	pid, n := cn.ssh_pid, cn.stat_connects
	for _ in 0 ..< 5 {
		remote_conn_look(cn)
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, cn.ssh_pid == pid && cn.stat_connects == n && remote_conn_state(cn) == .Online)
	testing.expect(t, cn.probe_at == {}, "it answered")
	remote_conn_stop(cn)
}

@(test)
test_remote_look_finds_a_dead_link :: proc(t: ^testing.T) {
	if diri_net_route() == 0 do return // with no network, silence proves nothing and the link gets longer
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	g_remote_cfg.ping_ms = 20_000 // the ordinary rule doesn't come round in this test's time
	g_remote_cfg.dead_ms = 60_000
	g_remote_cfg.probe_ms = 700
	cn := remote_conn_start("fixture")
	defer remote_conn_stop(cn)
	if !testing.expect(t, storm_wait(cn, .Online, 30_000)) do return
	pid := cn.ssh_pid
	posix.kill(-pid, .SIGSTOP)
	remote_conn_look(cn)
	time.sleep(300 * time.Millisecond)
	testing.expect_value(t, cn.ssh_pid, pid) // it still has time
	for _ in 0 ..< 500 {
		if cn.ssh_pid != pid && remote_conn_state(cn) == .Online do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, cn.ssh_pid != pid && remote_conn_state(cn) == .Online, "a new link")
	posix.kill(-pid, .SIGKILL)
}

@(test)
test_remote_look_leaves_a_hanging_attempt :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	_ = os.write_entire_file(strings.concatenate({f.root, "/hang"}, context.temp_allocator), []u8{})
	cn := remote_conn_start("hangs-once")
	defer remote_conn_stop(cn)
	for _ in 0 ..< 500 {
		if storm_spawns(&f) == 1 do break
		time.sleep(10 * time.Millisecond)
	}
	time.sleep(200 * time.Millisecond) // ssh waits for a host that won't answer
	remote_conn_look(cn)
	testing.expect(t, storm_wait(cn, .Online, 10_000), "asked again")
	testing.expect_value(t, remote_conn_err(cn), "")
}

@(test)
test_remote_look_keeps_a_fatal_error :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	cn := remote_conn_start("not a host name")
	defer remote_conn_stop(cn)
	for _ in 0 ..< 500 {
		if sync.atomic_load(&cn.fatal) && remote_conn_state(cn) == .Offline do break
		time.sleep(10 * time.Millisecond)
	}
	remote_conn_look(cn)
	time.sleep(200 * time.Millisecond)
	testing.expect(t, sync.atomic_load(&cn.fatal) && remote_conn_state(cn) == .Offline)
}

// ── Waking (remote_wake.odin) ────────────────────────────────────────────────

// A listener on this computer stands in for the host's wake address; nothing is broadcast.
@(private = "file")
wake_listener :: proc(t: ^testing.T) -> (sock: net.UDP_Socket, target: Wake_Target, ok: bool) {
	err: net.Network_Error
	sock, err = net.make_bound_udp_socket(net.IP4_Loopback, 0)
	if !testing.expect(t, err == nil) do return
	_ = net.set_blocking(sock, false)
	ep, _ := net.bound_endpoint(sock)
	mac, _ := wake_parse_mac("00:1b:2c:3d:4e:5f")
	g_remote_cfg.wake_no_broadcast = true
	g_remote_cfg.wake_retry_ms = 60
	g_remote_cfg.wake_resend_ms = 250
	return sock, {mac, "127.0.0.1", ep.port}, true
}

@(private = "file")
wake_heard :: proc(sock: net.UDP_Socket) -> (n: int) {
	buf: [256]u8
	for {
		got, _, err := net.recv_udp(sock, buf[:])
		if err != nil || got != WAKE_PACKET_LEN do return
		n += 1
	}
}

@(test)
test_remote_wake_keeps_trying_then_connects :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	sock, target, lok := wake_listener(t)
	if !lok do return
	defer net.close(sock)
	g_remote_cfg.wake_window_ms = 60_000
	// The ordinary back-off would not come round in this test's time.
	g_remote_cfg.backoff_base_ms = 60_000
	g_remote_cfg.backoff_cap_ms = 60_000

	cn := remote_conn_start("sleeping-pc", lazy = true)
	defer remote_conn_stop(cn)
	time.sleep(200 * time.Millisecond)
	testing.expect_value(t, storm_spawns(&f), 0) // never by itself
	testing.expect_value(t, wake_heard(sock), 0)

	remote_conn_begin_wake(cn, target)
	for cn.stat_connects < 6 && remote_conn_waking(cn) do time.sleep(10 * time.Millisecond)
	for _ in 0 ..< 100 {
		if cn.stat_wake_sends >= 2 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, cn.stat_connects >= 6) // well past the three failures that mean offline
	testing.expect(t, remote_conn_waking(cn))
	testing.expect_value(t, remote_conn_state(cn), Remote_Host_State.Connecting)
	testing.expect(t, cn.stat_wake_sends >= 2)
	testing.expect(t, wake_heard(sock) >= 2)

	_ = os.write_entire_file(strings.concatenate({f.root, "/awake"}, context.temp_allocator), []u8{})
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "online once it is up (err=%s)", remote_conn_err(cn))
	testing.expect(t, !remote_conn_waking(cn))
	testing.expect(t, !remote_conn_wake_missed(cn))
	sends := cn.stat_wake_sends
	time.sleep(400 * time.Millisecond)
	testing.expect_value(t, cn.stat_wake_sends, sends) // nothing more is sent
}

@(test)
test_remote_wake_runs_out :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	sock, target, lok := wake_listener(t)
	if !lok do return
	defer net.close(sock)
	g_remote_cfg.wake_window_ms = 500

	cn := remote_conn_start("sleeping-pc", lazy = true)
	defer remote_conn_stop(cn)
	remote_conn_begin_wake(cn, target)
	for _ in 0 ..< 300 {
		if remote_conn_wake_missed(cn) do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, remote_conn_wake_missed(cn))
	testing.expect(t, storm_wait(cn, .Idle, 5_000)) // nothing else wants it
	n := storm_spawns(&f)
	time.sleep(500 * time.Millisecond)
	testing.expect_value(t, storm_spawns(&f), n)

	remote_conn_begin_wake(cn, target) // the next try starts clean
	testing.expect(t, !remote_conn_wake_missed(cn))
}

@(test)
test_remote_wake_stops_when_refused :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	sock, target, lok := wake_listener(t)
	if !lok do return
	defer net.close(sock)
	cn := remote_conn_start("refuses-pc")
	defer remote_conn_stop(cn)
	remote_conn_begin_wake(cn, target)
	for _ in 0 ..< 500 {
		if !remote_conn_waking(cn) do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !remote_conn_waking(cn)) // it is up: the rest of the five minutes is no use
	testing.expect(t, !remote_conn_wake_missed(cn))
	testing.expect(t, strings.contains(remote_conn_err(cn), "Permission denied"))
}

// ── Duplicate hosts ──────────────────────────────────────────────────────────

@(test)
test_remote_duplicate_hosts_merged :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	testing.expect_value(t, remote_parse_ssh_g("user cristi\nhostname Forge\nport 22\n"), "cristi@forge:22")
	testing.expect_value(t, remote_parse_ssh_g("user cristi\n"), "")

	// `ssh -G` through the fake ssh: "forge" and "cristi@forge" are one destination.
	{
		f, ok := storm_make(t)
		if !ok do return
		testing.expect_value(t, remote_ssh_dest("forge"), "cristi@forge:22")
		testing.expect_value(t, remote_ssh_dest("cristi@forge"), "cristi@forge:22")
		testing.expect_value(t, remote_ssh_dest("root@forge"), "root@forge:22")
		testing.expect_value(t, storm_spawns(&f), 0) // resolving never connects
		storm_destroy(&f)
	}

	sync.mutex_lock(&g_dterm_test_mu) // swaps g_remote, which other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_remote
	defer g_remote = saved
	g_remote = {no_persist = true, booted = true}
	defer {
		for &h in g_remote.hosts {remote_host_entry_free_extra(&h); delete(h.name)}
		delete(g_remote.hosts)
		for cn in g_remote.conns do remote_conn_stop(cn)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		for r in g_remote.records {delete(r.sid); delete(r.host)}
		delete(g_remote.records)
	}
	add :: proc(name, dest: string, added: i64) {
		append(&g_remote.hosts, Remote_Host_Entry{name = strings.clone(name), dest = strings.clone(dest), added = added})
		append(&g_remote.conns, remote_conn_start(name, lazy = true)) // lazy: no ssh in this test
		append(&g_remote.list_seen, 0)
	}
	add("forge", "cristi@forge:22", 100)        // oldest, no sessions
	g_remote.hosts[0].mac = strings.clone("00:1b:2c:3d:4e:5f")
	g_remote.hosts[0].wake_addr = strings.clone("home.example.net")
	g_remote.hosts[0].wake_port = 40009
	add("gpu-box", "me@gpu-box:22", 150)
	add("cristi@forge", "cristi@forge:22", 200) // newer, but it has the sessions
	add("root@forge", "root@forge:22", 300)     // another user: another destination
	append(&g_remote.records, Remote_Record{sid = strings.clone("s1"), host = strings.clone("cristi@forge")})
	append(&g_remote.records, Remote_Record{sid = strings.clone("s2"), host = strings.clone("forge")})
	append(&g_remote.records, Remote_Record{sid = strings.clone("s3"), host = strings.clone("cristi@forge")})
	g_remote.machine = 1 // "forge" chosen for new sessions

	plan := remote_dedupe_plan(g_remote.hosts[:], g_remote.records[:])
	testing.expect_value(t, plan[0], 2) // forge -> cristi@forge (sessions win over age)
	testing.expect_value(t, plan[2], 2)
	testing.expect_value(t, plan[1], 1)
	testing.expect_value(t, plan[3], 3)

	testing.expect_value(t, remote_dedupe_apply(), 1)
	testing.expect_value(t, len(g_remote.hosts), 3)
	testing.expect_value(t, len(g_remote.conns), 3)
	testing.expect_value(t, g_remote.hosts[0].name, "gpu-box")
	testing.expect_value(t, g_remote.hosts[1].name, "cristi@forge")
	testing.expect_value(t, g_remote.hosts[2].name, "root@forge")
	// Every session now points at the kept entry; the old name still finds it.
	for r in g_remote.records do testing.expect_value(t, r.host, "cristi@forge")
	testing.expect_value(t, remote_host_index("forge"), 1)
	testing.expect_value(t, remote_host_conn("forge"), g_remote.conns[1])
	testing.expect_value(t, g_remote.machine, 2) // still the same machine
	testing.expect_value(t, remote_dedupe_apply(), 0) // idempotent

	// How to wake the machine moved to the kept entry, which didn't know.
	testing.expect_value(t, g_remote.hosts[1].mac, "00:1b:2c:3d:4e:5f")
	testing.expect_value(t, g_remote.hosts[1].wake_addr, "home.example.net")
	testing.expect_value(t, g_remote.hosts[1].wake_port, 40009)

	// The merge survives a restart: dest and aliases are in hosts.json.
	js := remote_hosts_json(g_remote.hosts[:])
	back := remote_parse_hosts(transmute([]u8)js, context.temp_allocator)
	testing.expect_value(t, len(back), 3)
	testing.expect_value(t, back[1].dest, "cristi@forge:22")
	testing.expect_value(t, back[1].mac, "00:1b:2c:3d:4e:5f")
	testing.expect_value(t, len(back[1].aliases), 1)
	if len(back[1].aliases) == 1 do testing.expect_value(t, back[1].aliases[0], "forge")
}

// ── A Windows host: no `sh`, the helper put there by PowerShell and started by its path ──

@(test)
test_remote_windows_host_connects :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)

	cn := remote_conn_start("winbox")
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "online (err=%s)", remote_conn_err(cn))
	testing.expect_value(t, cn.stat_uploads, 1)
	testing.expect_value(t, storm_spawns(&f), 4) // the script, the question, the helper, the link
	testing.expect(t, !cn.not_windows)

	// The link drops: the next one is a single ssh.
	posix.kill(cn.ssh_pid, .SIGKILL)
	for _ in 0 ..< 500 {
		if cn.stat_connects >= 3 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, storm_wait(cn, .Online, 30_000))
	testing.expect_value(t, storm_spawns(&f), 5)

	// The helper is gone (another Diri cleaned up): asked again, put back.
	bin := strings.concatenate({f.home, "/.diri-odin-host/bin"}, context.temp_allocator)
	_ = os.remove_all(bin)
	posix.kill(cn.ssh_pid, .SIGKILL)
	for _ in 0 ..< 3000 {
		if cn.stat_uploads >= 2 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, cn.stat_uploads, 2)
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "back online (err=%s)", remote_conn_err(cn))
	remote_conn_stop(cn)
}

// Git for Windows on PATH: `sh` runs the script, and names a system it can't be installed on.
@(test)
test_remote_windows_host_with_git_sh :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	cn := remote_conn_start("wingit")
	testing.expectf(t, storm_wait(cn, .Online, 30_000), "online (err=%s)", remote_conn_err(cn))
	testing.expect_value(t, cn.stat_uploads, 1)
	remote_conn_stop(cn)
}

@(test)
test_remote_windows_host_with_powershell_default :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	cn := remote_conn_start("winps")
	for _ in 0 ..< 1500 {
		if len(remote_conn_err(cn)) > 0 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, remote_conn_err(cn), REMOTE_WIN_SHELL_MSG)
	testing.expect_value(t, cn.stat_uploads, 0)
	remote_conn_stop(cn)
}

// A host that fails every command keeps its own words, and is asked about Windows once.
@(test)
test_remote_failing_shell_is_not_windows :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	cn := remote_conn_start("grumpy")
	for _ in 0 ..< 1500 {
		if cn.stat_connects >= 4 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, remote_conn_err(cn), "This account is currently not available.")
	testing.expect(t, cn.not_windows)
	remote_conn_stop(cn)
	tries := 0
	if data, err := os.read_entire_file_from_path(strings.concatenate({f.root, "/encoded"}, context.temp_allocator), context.temp_allocator); err == nil do tries = strings.count(string(data), "\n")
	testing.expect_value(t, tries, 1)
}

// ── Notices on a connection that works ───────────────────────────────────────

// What a current ssh prints on every connection to an older server, such as the one in Windows.
OLD_SERVER_NOTICE :: "** WARNING: connection is not using a post-quantum key exchange algorithm.\r\n** This session may be vulnerable to \"store now, decrypt later\" attacks.\r\n** The server may need to be upgraded. See https://openssh.com/pq.html\r\n"

@(test)
test_remote_ssh_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, remote_ssh_words(""), "")
	testing.expect_value(t, remote_ssh_words(OLD_SERVER_NOTICE), "")
	testing.expect_value(t, remote_ssh_words("Warning: Permanently added 'pc' (ED25519) to the list of known hosts.\r\n" + OLD_SERVER_NOTICE + "me@pc: Permission denied (publickey).\r\n"), "me@pc: Permission denied (publickey).")
	testing.expect_value(t, remote_ssh_words("one\r\n" + OLD_SERVER_NOTICE + "\r\ntwo\n"), "one\ntwo")
	testing.expect_value(t, remote_ssh_words("#< CLIXML\r\n<Objs Version=\"1.1.0.1\">x</Objs>"), "")
}

@(test)
test_remote_ssh_let_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, remote_ssh_let_in(1, ""))
	testing.expect(t, remote_ssh_let_in(255, "The system cannot find the path specified."))
	testing.expect(t, !remote_ssh_let_in(0, ""))
	testing.expect(t, !remote_ssh_let_in(-1, ""))
	for words in ([]string{"", "ssh: connect to host pc port 22: Connection refused", "Host key verification failed.", "me@pc: Permission denied (publickey).", "Connection closed by 192.0.2.7 port 22"}) do testing.expect(t, !remote_ssh_let_in(255, words), words)
}

@(private = "file")
storm_old_server :: proc(f: ^Storm_Fixture) {
	_ = os.write_entire_file(strings.concatenate({f.root, "/oldserver"}, context.temp_allocator), transmute([]u8)string(OLD_SERVER_NOTICE))
}

@(test)
test_remote_old_server_connects :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	storm_old_server(&f)
	for name in ([]string{"forge", "winbox", "wingit", "winsplit"}) {
		_ = os.remove_all(strings.concatenate({f.home, "/.diri-odin-host/bin"}, context.temp_allocator))
		cn := remote_conn_start(name)
		testing.expectf(t, storm_wait(cn, .Online, 30_000), "%s online (err=%s)", name, remote_conn_err(cn))
		testing.expect_value(t, remote_conn_err(cn), "")
		testing.expect_value(t, cn.stat_uploads, 1)
		remote_conn_stop(cn)
	}
	out, code, ran := phone_run(remote_ssh_argv("forge", "echo fine"), "", 1 << 16, 10_000)
	testing.expect(t, ran && code == 0)
	testing.expect_value(t, out, "fine\n")
}

// Each way to fail keeps its own words, and the setup page stops at the right step.
@(test)
test_remote_old_server_keeps_the_real_reason :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	f, ok := storm_make(t)
	if !ok do return
	defer storm_destroy(&f)
	storm_old_server(&f)
	Case :: struct {
		host, err: string,
		at:        Remote_Setup_Step,
	}
	for c in ([]Case{
		{"unreachable", "ssh: connect to host unreachable port 22: Connection refused", .Answers},
		{"sleeping", "ssh: connect to host sleeping port 22: Host is down", .Answers},
		{"hush", "ssh connection failed", .Answers}, // only the notice
		{"stranger", "No ED25519 host key is known for stranger and you have requested strict checking.", .Trusted},
		{"changed", "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@", .Trusted},
		{"refuses", "me@refuses: Permission denied (publickey).", .Key},
		{"slow", "me@slow: Permission denied (publickey).", .Key}, // well after the notice
		{"grumpy", "This account is currently not available.", .Ready},
		{"full", "cat: write error: No space left on device", .Ready},
		{"winps", REMOTE_WIN_SHELL_MSG, .Ready},
	}) {
		cn := remote_conn_start(c.host)
		for _ in 0 ..< 1500 {
			if len(remote_conn_err(cn)) > 0 do break
			time.sleep(10 * time.Millisecond)
		}
		err := remote_first_line(remote_conn_err(cn))
		testing.expect_value(t, err, c.err)
		at, stuck := remote_setup_step(false, {}, err)
		testing.expectf(t, at == c.at && stuck, "%s stops at %v", c.host, at)
		remote_conn_stop(cn)
	}
}

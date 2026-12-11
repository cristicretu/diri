package diri

// Moving sessions between machines (machine_move.odin, ../move): deterministic tests. Repositories,
// homes and the "host" are temp directories; the host is reached through a fake ssh that runs the
// command locally with HOME set to the host's home, so the real helper (build/host) does the work.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../sysport/posix"
import mv "../move"
import rp "../rproto"

@(private = "file")
MV_FAKE_SSH :: `#!/bin/sh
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
esac
exec /bin/sh -c "$*"
`

@(private = "file")
MT_CONV :: "0b5e7c2a-41d3-4c8e-9f60-2d7a1b3c4e5f"

@(private = "file")
mt_counter: int

@(private = "file")
g_mt_mu: sync.Mutex // the tests share the process env (git identity, HOME)

@(private = "file")
Mt :: struct {
	root:     string,
	mac_home: string,
	host_home: string,
	repo:     string, // this Mac's checkout (real path)
	cwd:      string, // the session's folder in it
	build:    string,
}

// /bin/sh -c `script` in `dir`; the output, or a failed test.
@(private = "file")
mt_sh :: proc(t: ^testing.T, dir, script: string, loc := #caller_location) -> string {
	st, out, errb, err := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	testing.expectf(t, err == nil && st.exit_code == 0, "sh %q: %s %s", script, string(out), string(errb), loc = loc)
	return strings.trim_space(string(out))
}

@(private = "file")
mt_read :: proc(path: string) -> string {
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	return string(data)
}

@(private = "file")
mt_git_env :: proc(cfg: string) {
	os.set_env("GIT_CONFIG_GLOBAL", cfg)
	os.set_env("GIT_CONFIG_NOSYSTEM", "1")
	os.set_env("GIT_AUTHOR_NAME", "Test")
	os.set_env("GIT_AUTHOR_EMAIL", "test@example.com")
	os.set_env("GIT_COMMITTER_NAME", "Test")
	os.set_env("GIT_COMMITTER_EMAIL", "test@example.com")
}

@(private = "file")
mt_git_env_end :: proc() {
	for k in ([]string{"GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"}) do os.unset_env(k)
}

// An origin, this Mac's checkout of it on feat/x with an unpushed commit, a staged and an unstaged
// change and untracked files, and a Claude conversation for the session in parser/src.
@(private = "file")
mt_make :: proc(t: ^testing.T) -> (m: Mt) {
	mt_counter += 1
	m.root = fmt.aprintf("/tmp/dmv%d-%d", posix.getpid(), mt_counter)
	_ = os.remove_all(m.root)
	_ = os.make_directory_all(m.root)
	m.root = strings.clone(mt_sh(t, m.root, "pwd -P"))
	// The origin answers to a real-looking URL, so both machines know the repository by it.
	cfg := fmt.tprintf("%s/gitconfig", m.root)
	_ = os.write_entire_file(cfg, transmute([]u8)fmt.tprintf("[url \"%s/parser.git\"]\n\tinsteadOf = https://example.com/acme/parser.git\n", m.root))
	mt_git_env(cfg)
	m.mac_home = fmt.aprintf("%s/mac", m.root)
	m.host_home = fmt.aprintf("%s/host", m.root)
	_ = os.make_directory_all(m.mac_home)
	_ = os.make_directory_all(m.host_home)
	mt_sh(t, m.root, `git init -q --bare -b main parser.git && git clone -q https://example.com/acme/parser.git mac/parser 2>/dev/null
cd mac/parser && mkdir src && echo one > a.txt && echo b > b.txt && echo s > src/main.c && git add . && git commit -qm one && git push -q origin HEAD:main
git checkout -qb feat/x && echo two >> a.txt && git commit -qam two
echo staged >> a.txt && git add a.txt
echo unstaged >> b.txt
echo new > new.txt && mkdir -p tools && printf '#!/bin/sh\necho hi\n' > tools/run.sh && chmod +x tools/run.sh`)
	m.repo = fmt.aprintf("%s/mac/parser", m.root)
	m.cwd = fmt.aprintf("%s/src", m.repo)
	dir := fmt.tprintf("%s/.claude/projects/%s", m.mac_home, mv.claude_project_dir(m.cwd))
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/%s.jsonl", dir, MT_CONV), transmute([]u8)string("{\"type\":\"user\",\"n\":1}\n"))
	return
}

@(private = "file")
mt_destroy :: proc(m: ^Mt) {
	_ = os.remove_all(m.root)
	delete(m.root); delete(m.mac_home); delete(m.host_home); delete(m.repo); delete(m.cwd)
	mt_git_env_end()
}

@(test)
test_move_pack_apply_round_trip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mt_mu)
	defer sync.mutex_unlock(&g_mt_mu)
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	m := mt_make(t)
	defer mt_destroy(&m)
	head := mt_sh(t, m.repo, "git rev-parse HEAD")

	// This Mac -> host: the host has no copy, so it clones and applies there.
	p, err := mv.pack(m.cwd, "Claude", MT_CONV, m.mac_home)
	if !testing.expect_value(t, err, "") do return
	testing.expect(t, p.meta.bundle, "the unpushed commit travels in a bundle")
	testing.expect_value(t, p.meta.subdir, "src")
	stream := make([dynamic]u8)
	defer delete(stream)
	mv.encode(&stream, nil, &p)
	_, _, q, has, ok := mv.decode(stream[:])
	if !testing.expect(t, ok && has, "the stream decodes") do return
	req := mv.Request{wt_root = fmt.tprintf("%s/wt", m.host_home)}
	res, uerr := mv.unpack(&q, &req, m.host_home, nil)
	if !testing.expect_value(t, uerr, "") do return
	top := fmt.tprintf("%s/parser", m.host_home)
	testing.expect_value(t, res.cwd, fmt.tprintf("%s/src", top))
	testing.expect_value(t, res.fp, p.meta.fp) // the same tree, byte for byte
	testing.expect_value(t, mt_sh(t, top, "git rev-parse HEAD"), head)
	testing.expect_value(t, mt_sh(t, top, "git symbolic-ref --short HEAD"), "feat/x")
	testing.expect_value(t, mt_sh(t, top, "git diff --cached --name-only"), "a.txt")
	testing.expect_value(t, mt_sh(t, top, "git diff --name-only"), "b.txt")
	testing.expect_value(t, mt_read(fmt.tprintf("%s/new.txt", top)), "new\n")
	testing.expect_value(t, mt_sh(t, top, "test -x tools/run.sh && echo x"), "x")
	host_tx := fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", m.host_home, mv.claude_project_dir(res.cwd), MT_CONV)
	testing.expect_value(t, mt_read(host_tx), "{\"type\":\"user\",\"n\":1}\n")

	// The agent works on the host: a commit, an edit, a turn.
	mt_sh(t, top, "echo host > c.txt && git add c.txt && git commit -qm three && echo more >> new.txt")
	_ = os.write_entire_file(host_tx, transmute([]u8)string("{\"type\":\"user\",\"n\":1}\n{\"type\":\"assistant\",\"n\":2}\n"))
	host_head := mt_sh(t, top, "git rev-parse HEAD")

	// Host -> this Mac: the tree left behind is replaced exactly, the conversation lands under its cwd.
	p2, err2 := mv.pack(res.cwd, "Claude", MT_CONV, m.host_home)
	if !testing.expect_value(t, err2, "") do return
	back := mv.Request{hint = m.repo, allow = {p.meta.fp}}
	res2, uerr2 := mv.unpack(&p2, &back, m.mac_home, nil)
	if !testing.expect_value(t, uerr2, "") do return
	testing.expect_value(t, res2.cwd, m.cwd)
	testing.expect_value(t, mt_sh(t, m.repo, "git rev-parse HEAD"), host_head)
	testing.expect_value(t, mt_read(fmt.tprintf("%s/c.txt", m.repo)), "host\n")
	testing.expect_value(t, mt_read(fmt.tprintf("%s/new.txt", m.repo)), "new\nmore\n")
	testing.expect_value(t, mt_sh(t, m.repo, "git diff --name-only"), "b.txt")
	mac_tx := fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", m.mac_home, mv.claude_project_dir(m.cwd), MT_CONV)
	testing.expect(t, strings.contains(mt_read(mac_tx), `"n":2`), "the new turn came back")

	// Someone else's edit here: never overwritten.
	mt_sh(t, m.repo, "echo mine >> b.txt")
	_, uerr3 := mv.unpack(&p2, &back, m.mac_home, nil)
	testing.expect_value(t, uerr3, "~/parser has changes that aren't this session's")
	testing.expect(t, strings.has_suffix(mt_read(fmt.tprintf("%s/b.txt", m.repo)), "mine\n"), "the edit is still there")
}

@(test)
test_move_codex_transcript_keeps_its_date_path :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mt_mu)
	defer sync.mutex_unlock(&g_mt_mu)
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	m := mt_make(t)
	defer mt_destroy(&m)
	id := "019a6f2e-1b2c-7d3e-8f40-5a6b7c8d9e0f"
	rel := fmt.tprintf("2026/12/11/rollout-2026-12-11T09-00-00-%s.jsonl", id)
	src := fmt.tprintf("%s/.codex/sessions/%s", m.mac_home, rel)
	_ = os.make_directory_all(src[:strings.last_index_byte(src, '/')])
	_ = os.write_entire_file(src, transmute([]u8)string("{\"codex\":1}\n"))
	p, err := mv.pack(m.cwd, "Codex", id, m.mac_home)
	if !testing.expect_value(t, err, "") do return
	testing.expect_value(t, p.meta.codex_rel, rel)
	req: mv.Request
	_, uerr := mv.unpack(&p, &req, m.host_home, nil)
	if !testing.expect_value(t, uerr, "") do return
	testing.expect_value(t, mt_read(fmt.tprintf("%s/.codex/sessions/%s", m.host_home, rel)), "{\"codex\":1}\n")
	testing.expect_value(t, mv.codex_rollout_id(src), id)
}

// ── The whole move, through the app and a host ───────────────────────────────

@(private = "file")
mt_host :: proc(t: ^testing.T, m: ^Mt) -> bool {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	man := ""
	for cand in ([]string{"build/host/manifest.tsv", "../build/host/manifest.tsv", "diri-odin/build/host/manifest.tsv"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(p) {
			man = p
			break
		}
	}
	if !testing.expect(t, len(man) > 0, "build/host/manifest.tsv missing: run diri-odin/host/build.sh") do return false
	dir := man[:strings.last_index_byte(man, '/')]
	art := fmt.tprintf("%s/art", m.root)
	_ = os.make_directory_all(art)
	rest := mt_read(man)
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) != 4 || f[0] != "darwin-arm64" do continue
		bin, _ := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, f[3]), context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/%s", art, f[3]), bin)
		_ = os.write_entire_file(fmt.tprintf("%s/manifest.tsv", art), transmute([]u8)fmt.tprintf("%s\n", line))
		m.build = strings.clone(f[1])
	}
	ssh := fmt.tprintf("%s/ssh", m.root)
	_ = os.write_entire_file(ssh, transmute([]u8)string(MV_FAKE_SSH))
	posix.chmod(strings.clone_to_cstring(ssh, context.temp_allocator), posix.S_IRWXU)
	g_remote_cfg = Remote_Config{ssh_path = strings.clone(ssh), artifact_dir = strings.clone(art), extra_env = make([]string, 1)}
	g_remote_cfg.extra_env[0] = fmt.aprintf("HOME=%s", m.host_home)
	// Agents started on the host are a stand-in that prints how it was started: a test never runs
	// a real agent.
	bin := fmt.tprintf("%s/bin", m.root)
	_ = os.make_directory_all(bin)
	for name in ([]string{"claude", "codex"}) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", bin, name), transmute([]u8)fmt.tprintf("#!/bin/sh\necho \"%s $*\"\necho \"in $PWD\"\nexec cat\n", name))
		posix.chmod(fmt.ctprintf("%s/%s", bin, name), posix.S_IRWXU)
	}
	g_move_spawn_env = make([]string, 1, runtime.heap_allocator())
	g_move_spawn_env[0] = fmt.aprintf("PATH=%s:/usr/bin:/bin", bin, allocator = runtime.heap_allocator())
	return len(m.build) > 0
}

@(private = "file")
mt_host_end :: proc(m: ^Mt) {
	sdir := fmt.tprintf("%s/.diri-odin-host/s", m.host_home)
	if fis, err := os.read_directory_by_path(sdir, -1, context.temp_allocator); err == nil {
		for fi in fis {
			if !strings.has_suffix(fi.name, ".meta") do continue
			_ = mt_kill_holder(m, fi.name[:len(fi.name) - 5])
			meta := mt_read(fmt.tprintf("%s/%s", sdir, fi.name)) // and by pid, should the socket be gone
			if i := strings.index(meta, "\npid="); i >= 0 {
				rest := meta[i + 5:]
				pid := 0
				for c in transmute([]u8)rest {
					if c < '0' || c > '9' do break
					pid = pid * 10 + int(c - '0')
				}
				if pid > 1 do posix.kill(posix.pid_t(pid), .SIGTERM)
			}
		}
	}
	for e in g_move_spawn_env do delete(e, runtime.heap_allocator())
	delete(g_move_spawn_env, runtime.heap_allocator())
	g_move_spawn_env = nil
	delete(m.build)
	delete(g_remote_cfg.ssh_path); delete(g_remote_cfg.artifact_dir)
	for e in g_remote_cfg.extra_env do delete(e)
	delete(g_remote_cfg.extra_env)
	g_remote_cfg = {}
}

@(private = "file")
mt_kill_holder :: proc(m: ^Mt, sid: string) -> bool {
	fd := diri_uds_connect(fmt.ctprintf("%s/.diri-odin-host/s/%s.sock", m.host_home, sid))
	if fd < 0 do return false
	buf: [dynamic]u8
	defer delete(buf)
	rp.write_hello(&buf, m.build)
	rp.write_sid(&buf, .Kill, sid)
	diri_fd_write_all(fd, raw_data(buf[:]), i32(len(buf)))
	time.sleep(20 * time.Millisecond)
	diri_fd_close(fd)
	return true
}

// Runs the move until it settles.
@(private = "file")
mt_run :: proc(t: ^testing.T, app: ^App_State, idx, dst: int, loc := #caller_location) -> bool {
	if !testing.expect(t, move_start(app, idx, dst), "move starts", loc = loc) do return false
	for _ in 0 ..< 6000 {
		move_tick(app)
		if !move_busy() do return true
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, false, "move finished in time", loc = loc)
	return false
}

@(test)
test_move_session_to_host_and_back :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mt_mu)
	defer sync.mutex_unlock(&g_mt_mu)
	sync.mutex_lock(&g_dterm_test_mu) // swaps g_remote and HOME
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_fixture_mu) // g_remote_cfg
	defer sync.mutex_unlock(&g_fixture_mu)
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	m := mt_make(t)
	defer mt_destroy(&m)
	if !mt_host(t, &m) do return
	defer mt_host_end(&m)
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	os.set_env("HOME", m.mac_home)
	saved := g_remote
	defer g_remote = saved
	g_remote = {booted = true, no_persist = true}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, remote_conn_start("forge"))
	append(&g_remote.list_seen, 0)
	defer {
		remote_conn_stop(g_remote.conns[0])
		delete(g_remote.hosts); delete(g_remote.conns); delete(g_remote.list_seen); delete(g_remote.records)
		delete(g_remote.links); delete(g_remote.closed)
	}
	g_move_no_spawn = true
	defer g_move_no_spawn = false
	clear(&g_move_left)
	g_move_left_loaded = true

	app := new(App_State)
	defer free(app)
	app.group_count = 1
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], m.repo)
	a := &app.agents[0]
	a^ = Agent_Thread{kind = .Terminal, term_slot = -1, browser_slot = -1, note_slot = -1, term_agent = .Claude, group = 0, sort_ts = 1000, named = true}
	a.id_len = copy(a.id_buf[:], "dt00000000000000a1")
	a.title_len = copy(a.title_buf[:], "Fix the parser")
	a.term_cwd_len = copy(a.term_cwd_buf[:], m.cwd)
	a.term_resume_len = copy(a.term_resume_buf[:], MT_CONV)
	a.term_group_path_len = copy(a.term_group_path_buf[:], m.repo)
	app.agent_count = 1

	// 1. This Mac -> forge.
	if !mt_run(t, app, 0, 1) do return
	testing.expectf(t, len(g_move_notice.text) == 0, "no error line (%q)", g_move_notice.text)
	a = &app.agents[0]
	if !testing.expect(t, remote_agent_is(a), "the row is now the session on forge") do return
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Fix the parser")
	testing.expect(t, a.named && a.group == 0 && a.sort_ts == 1000, "same name, project and place")
	ri := remote_record_index(remote_agent_sid(a))
	if !testing.expect(t, ri >= 0) do return
	rec := g_remote.records[ri]
	host_top := fmt.tprintf("%s/parser", m.host_home)
	testing.expect_value(t, rec.cwd, fmt.tprintf("%s/src", host_top))
	testing.expect_value(t, rec.conv, MT_CONV)
	testing.expect_value(t, rec.project, m.repo)
	testing.expect_value(t, mt_read(fmt.tprintf("%s/new.txt", host_top)), "new\n")
	testing.expect_value(t, mt_sh(t, host_top, "git diff --cached --name-only"), "a.txt")
	host_tx := fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", m.host_home, mv.claude_project_dir(rec.cwd), MT_CONV)
	testing.expect_value(t, mt_read(host_tx), "{\"type\":\"user\",\"n\":1}\n")
	// The holder there was started in that folder.
	meta := ""
	for _ in 0 ..< 250 {
		meta = mt_read(fmt.tprintf("%s/.diri-odin-host/s/%s.meta", m.host_home, rec.sid))
		if len(meta) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expectf(t, strings.contains(meta, fmt.tprintf("cwd=%s/src", host_top)), "holder meta: %q", meta)

	// The agent works on forge.
	mt_sh(t, host_top, "echo host > c.txt && git add c.txt && git commit -qm three && echo more >> new.txt")
	_ = os.write_entire_file(host_tx, transmute([]u8)string("{\"type\":\"user\",\"n\":1}\n{\"type\":\"assistant\",\"n\":2}\n"))
	host_head := mt_sh(t, host_top, "git rev-parse HEAD")

	// 2. forge -> this Mac: back into the tree it left.
	if !mt_run(t, app, 0, 0) do return
	testing.expectf(t, len(g_move_notice.text) == 0, "no error line (%q)", g_move_notice.text)
	a = &app.agents[0]
	testing.expect(t, !remote_agent_is(a), "the row is local again")
	testing.expect_value(t, string(a.term_cwd_buf[:a.term_cwd_len]), m.cwd)
	testing.expect_value(t, string(a.term_resume_buf[:a.term_resume_len]), MT_CONV)
	testing.expect_value(t, len(g_remote.records), 0)
	testing.expect_value(t, mt_sh(t, m.repo, "git rev-parse HEAD"), host_head)
	testing.expect_value(t, mt_read(fmt.tprintf("%s/new.txt", m.repo)), "new\nmore\n")
	mac_tx := fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", m.mac_home, mv.claude_project_dir(m.cwd), MT_CONV)
	testing.expect(t, strings.contains(mt_read(mac_tx), `"n":2`), "the conversation came back")

	// 3. Someone edits forge's copy meanwhile; the session runs here. Moving fails before anything
	// stops, and the running agent stays as it was.
	mt_sh(t, host_top, "echo theirs >> b.txt")
	sleeper, serr := os.process_start({command = {"/bin/sleep", "60"}})
	if !testing.expect(t, serr == nil) do return
	ts := term_session_create(96, 30, true)
	ts.pid = i32(sleeper.pid)
	app.terms[0] = ts
	a.term_slot = 0
	before := strings.clone(agent_id(a), context.temp_allocator)
	if !mt_run(t, app, 0, 1) do return
	testing.expectf(t, strings.has_prefix(g_move_notice.text, "Couldn't move to forge.") && strings.contains(g_move_notice.text, "~/parser has changes"), "error line: %q", g_move_notice.text)
	testing.expect_value(t, agent_id(&app.agents[0]), before)
	testing.expect(t, app.terms[0] == ts && app.agents[0].term_slot == 0, "the terminal is untouched")
	testing.expect(t, posix.kill(posix.pid_t(sleeper.pid), posix.Signal(0)) == .OK, "the agent still runs")
	testing.expect(t, strings.has_suffix(mt_read(fmt.tprintf("%s/b.txt", host_top)), "theirs\n"), "forge's edit is kept")
	term_session_destroy(ts)
	app.terms[0] = nil
	_, _ = os.process_wait(sleeper)
	delete(g_move_notice.text)
	g_move_notice = {}
}

@(test)
test_move_to_unreachable_host_keeps_source :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mt_mu)
	defer sync.mutex_unlock(&g_mt_mu)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_fixture_mu)
	defer sync.mutex_unlock(&g_fixture_mu)
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	m := mt_make(t)
	defer mt_destroy(&m)
	if !mt_host(t, &m) do return
	defer mt_host_end(&m)
	g_remote_cfg.backoff_base_ms = 50
	g_remote_cfg.backoff_cap_ms = 100
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	os.set_env("HOME", m.mac_home)
	saved := g_remote
	defer g_remote = saved
	g_remote = {booted = true, no_persist = true}
	append(&g_remote.hosts, Remote_Host_Entry{name = "unreachable-box"})
	append(&g_remote.conns, remote_conn_start("unreachable-box", lazy = true))
	append(&g_remote.list_seen, 0)
	defer {
		remote_conn_stop(g_remote.conns[0])
		delete(g_remote.hosts); delete(g_remote.conns); delete(g_remote.list_seen)
	}
	app := new(App_State)
	defer free(app)
	a := &app.agents[0]
	a^ = Agent_Thread{kind = .Terminal, term_slot = -1, browser_slot = -1, note_slot = -1, term_agent = .Codex, group = -1}
	a.id_len = copy(a.id_buf[:], "dt00000000000000b2")
	a.term_cwd_len = copy(a.term_cwd_buf[:], m.cwd)
	app.agent_count = 1
	status_before := mt_sh(t, m.repo, "git status --porcelain")
	if !mt_run(t, app, 0, 1) do return
	testing.expect_value(t, g_move_notice.text, "Couldn't move to unreachable-box. Can't reach unreachable-box")
	testing.expect_value(t, agent_id(&app.agents[0]), "dt00000000000000b2")
	testing.expect_value(t, mt_sh(t, m.repo, "git status --porcelain"), status_before)
	delete(g_move_notice.text)
	g_move_notice = {}
}

// The menu, the move and the moved session through the real app_frame (headless Metal).
// DIRI_MOVE_PNG=<dir> writes the frames.
@(test)
test_move_session_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_mt_mu)
	defer sync.mutex_unlock(&g_mt_mu)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_fixture_mu)
	defer sync.mutex_unlock(&g_fixture_mu)
	context.allocator = runtime.default_allocator()
	defer free_all(context.temp_allocator)
	m := mt_make(t)
	defer mt_destroy(&m)
	if !mt_host(t, &m) do return
	defer mt_host_end(&m)
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := m.mac_home
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	os.set_env("HOME", home)
	png, has_png := os.lookup_env("DIRI_MOVE_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	saved_sock := g_dterm_sock
	g_dterm_sock = ""
	defer g_dterm_sock = saved_sock
	diri_os_wake_owner_only(true)
	defer {
		for i in 0 ..< MAX_TERM_SESSIONS do if g_app.terms[i] != nil {
			term_session_destroy(g_app.terms[i])
			g_app.terms[i] = nil
		}
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	saved := g_remote
	defer g_remote = saved
	g_remote = {booted = true, no_persist = true}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, remote_conn_start("forge", lazy = true))
	append(&g_remote.list_seen, 0)
	defer {
		remote_conn_stop(g_remote.conns[0])
		delete(g_remote.hosts); delete(g_remote.conns); delete(g_remote.list_seen); delete(g_remote.records)
		delete(g_remote.links); delete(g_remote.closed)
	}
	g_move_no_spawn = true
	defer g_move_no_spawn = false
	clear(&g_move_left)
	g_move_left_loaded = true
	idx := alloc_agent_at_front(&g_app)
	if !testing.expect(t, idx >= 0) do return
	a := &g_app.agents[idx]
	a^ = Agent_Thread{kind = .Terminal, term_slot = -1, browser_slot = -1, note_slot = -1, term_agent = .Claude, group = 0, sort_ts = diri_now_unix(), named = true}
	a.id_len = copy(a.id_buf[:], "dt00000000000000c3")
	a.title_len = copy(a.title_buf[:], "Fix the flaky upload test")
	a.term_cwd_len = copy(a.term_cwd_buf[:], m.cwd)
	a.term_resume_len = copy(a.term_resume_buf[:], MT_CONV)
	a.term_group_path_len = copy(a.term_group_path_buf[:], m.repo)
	sbg_mark_dirty(&g_app, true)
	sc_settle()

	// 1. The session's menu offers the host.
	x, y := sc_at("dt00000000000000c3")
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(3)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(&g_app, &items)
	at := -1
	for it, i in items[:n] do if it.action == .Move_Session do at = i
	if !testing.expect(t, at >= 0, "Move to forge is in the menu") do return
	testing.expect_value(t, items[at].label, "Move to forge")
	row_y := y + 6 + f32(at) * 30 + 14
	sc_frame(Event{kind = .Mouse_Move, x = x + 30, y = row_y})
	sc_settle(2)
	sc_shot("01-menu")

	// 2. One click moves it.
	sc_frame(Event{kind = .Mouse_Down, x = x + 30, y = row_y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x + 30, y = row_y})
	testing.expect(t, move_busy(), "the move started")
	sc_settle(2)
	sc_shot("02-moving")
	for _ in 0 ..< 3000 {
		sc_frame()
		if !move_busy() do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expectf(t, len(g_move_notice.text) == 0, "no error line (%q)", g_move_notice.text)
	if !testing.expect_value(t, len(g_remote.records), 1) do return
	rid := strings.concatenate({REMOTE_ID_PREFIX, g_remote.records[0].sid}, runtime.heap_allocator()) // frames free the temp allocator
	defer delete(rid, runtime.heap_allocator())
	ri := find_agent_idx_by_id(&g_app, rid)
	if !testing.expect(t, ri >= 0, "the row is the session on forge") do return

	// 3. Opened, it is a terminal on forge running the agent on its conversation.
	sc_click(rid)
	text := ""
	for _ in 0 ..< 750 {
		sc_frame()
		if ts := app_term_for_agent(&g_app, find_agent_idx_by_id(&g_app, rid)); ts != nil {
			text = dterm_plain_text(ts, context.temp_allocator)
			if strings.contains(text, "in /") do break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expectf(t, strings.contains(text, fmt.tprintf("claude --resume %s", MT_CONV)), "the agent resumed its conversation: %q", text)
	sc_settle(4)
	sc_shot("03-moved")

	// 4. Moving back while someone changed this Mac's copy: one line says why; nothing moves.
	mt_sh(t, m.repo, "echo mine >> b.txt")
	ri = find_agent_idx_by_id(&g_app, rid)
	testing.expect(t, move_start(&g_app, ri, 0))
	for _ in 0 ..< 3000 {
		sc_frame()
		if !move_busy() do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, g_move_notice.text, "Couldn't move to this Mac. ~/parser has changes that aren't this session's")
	testing.expect(t, find_agent_idx_by_id(&g_app, rid) >= 0, "still the session on forge")
	sc_settle(3)
	sc_shot("04-refused")
	delete(g_move_notice.text)
	g_move_notice = {}
}

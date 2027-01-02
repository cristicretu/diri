package diri

// Hermetic unit, concurrency, and daemon-gate tests for `claude_refresh_lock.odin`.
// Every test uses its own scratch directory (never touches ~/.claude, ~/.diri-odin, or real Keychain).

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
crl_test_dir :: proc(t: ^testing.T, tag: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.tprintf("%s/diri-crl-%s-%d-%d", tmp, tag, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	testing.expect(t, os.is_dir(dir), "create scratch test dir")
	return dir
}

@(private = "file")
crl_write_file :: proc(path, content: string) -> bool {
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		parts := strings.split(path[:slash], "/", context.temp_allocator)
		cur := ""
		for p, i in parts {
			if i == 0 && len(p) == 0 do continue
			cur = i == 0 ? p : fmt.tprintf("%s/%s", cur, p)
			if !os.exists(cur) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(cur, context.temp_allocator))
		}
	}
	return os.write_entire_file(path, transmute([]u8)content) == nil
}

@(private = "file")
crl_write_creds :: proc(config_dir: string, expires_at_ms: i64, secret := "sk-ant-oat01-TEST_SECRET") -> bool {
	body := fmt.tprintf(
		`{{"claudeAiOauth":{{"accessToken":"%s","refreshToken":"rt-%s","expiresAt":%d}}}}`,
		secret, secret, expires_at_ms,
	)
	return crl_write_file(fmt.tprintf("%s/.credentials.json", config_dir), body)
}

@(private = "file")
crl_write_exec :: proc(path, script: string) -> bool {
	if !crl_write_file(path, script) do return false
	when ODIN_OS != .Windows {
		_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	}
	return true
}

@(private = "file")
crl_age_path :: proc(path: string, secs_ago: i64) -> bool {
	when ODIN_OS != .Windows {
		now := diri_now_unix()
		t := posix.timespec{tv_sec = posix.time_t(now - secs_ago), tv_nsec = 0}
		times := [2]posix.timespec{t, t}
		return posix.utimensat(posix.AT_FDCWD, strings.clone_to_cstring(path, context.temp_allocator), &times, {}) == .OK
	} else {
		return false
	}
}

@(private = "file")
crl_daemon_cleanup :: proc(d: ^Daemon) {
	prewarm_clear(d)
	side_daemon_drop(d)
	suggest_claude_drop(d)
	bg_compact_drop(d)
	for &j in d.jobs {
		if j.pid > 0 && !j.exited {
			diri_proc_kill_group(j.pid)
			ec: i32
			if diri_proc_wait_nonblock(j.pid, &ec) == 0 do append(&d.reap_pids, j.pid)
		}
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	for &tj in d.title_jobs {
		if tj.pid > 0 && !tj.exited {
			diri_proc_kill_group(tj.pid)
			ec: i32
			if diri_proc_wait_nonblock(tj.pid, &ec) == 0 do append(&d.reap_pids, tj.pid)
		}
		daemon_title_job_destroy(&tj)
	}
	delete(d.title_jobs)
	claude_refresh_gate_destroy(d)
	deadline := diri_awake_ms() + 3000
	for len(d.reap_pids) > 0 && diri_awake_ms() < deadline {
		ri := 0
		for ri < len(d.reap_pids) {
			ec: i32
			if diri_proc_wait_nonblock(d.reap_pids[ri], &ec) != 0 do ordered_remove(&d.reap_pids, ri)
			else do ri += 1
		}
		if len(d.reap_pids) > 0 do diri_sleep_ms(10)
	}
	delete(d.reap_pids); delete(d.reap_hard)
	journal_daemon_close(d)
	turn_resume_daemon_destroy(&d.turn_resume)
	store_state_destroy(&d.state)
}

@(test)
test_claude_refresh_token_expiry_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	claude_refresh_cache_clear()
	defer claude_refresh_cache_clear()

	// 1. Direct JSON expiresAt parsing (ms, seconds normalization, float, invalid).
	ms1, ok1 := claude_oauth_parse_expires_at(transmute([]u8)string(`{"claudeAiOauth":{"accessToken":"a","expiresAt":1797512345678}}`))
	testing.expect(t, ok1)
	testing.expect_value(t, ms1, i64(1797512345678))

	ms2, ok2 := claude_oauth_parse_expires_at(transmute([]u8)string(`{"claudeAiOauth":{"expiresAt":1797512345}}`))
	testing.expect(t, ok2)
	testing.expect_value(t, ms2, i64(1797512345000))

	ms3, ok3 := claude_oauth_parse_expires_at(transmute([]u8)string(`{"claudeAiOauth":{"expiresAt":1797512345678.0}}`))
	testing.expect(t, ok3)
	testing.expect_value(t, ms3, i64(1797512345678))

	_, ok4 := claude_oauth_parse_expires_at(transmute([]u8)string(`{"claudeAiOauth":{"accessToken":"only"}}`))
	testing.expect(t, !ok4)
	_, ok5 := claude_oauth_parse_expires_at(transmute([]u8)string(`{"mcpOAuth":{"x":1}}`))
	testing.expect(t, !ok5)
	_, ok6 := claude_oauth_parse_expires_at(transmute([]u8)string(`not-json`))
	testing.expect(t, !ok6)

	// 2. Token state classification against CLAUDE_REFRESH_MARGIN_MS (5 min).
	root := crl_test_dir(t, "expiry")
	defer _ = os.remove_all(root)
	cfg := fmt.tprintf("%s/cfg", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg, context.temp_allocator))

	now_ms := i64(1_800_000_000_000)

	// Missing credentials -> .Missing -> needs lock.
	st, _ := claude_oauth_token_state(cfg, false, false, now_ms, bypass_cache = true)
	testing.expect_value(t, st, Claude_Token_State.Missing)
	testing.expect(t, claude_refresh_needs_lock(cfg, false, false, now_ms, bypass_cache = true))

	// Non-OAuth env -> .Not_Applicable -> never needs lock.
	st_api, _ := claude_oauth_token_state(cfg, false, true, now_ms, bypass_cache = true)
	testing.expect_value(t, st_api, Claude_Token_State.Not_Applicable)
	testing.expect(t, !claude_refresh_needs_lock(cfg, false, true, now_ms, bypass_cache = true))

	// Fresh (10 min left > 5 min margin) -> .Fresh -> no lock needed.
	testing.expect(t, crl_write_creds(cfg, now_ms + 10 * 60 * 1000))
	st_fresh, exp_fresh := claude_oauth_token_state(cfg, false, false, now_ms, bypass_cache = true)
	testing.expect_value(t, st_fresh, Claude_Token_State.Fresh)
	testing.expect_value(t, exp_fresh, now_ms + 10 * 60 * 1000)
	testing.expect(t, !claude_refresh_needs_lock(cfg, false, false, now_ms, bypass_cache = true))

	// Near expiry (2 min left <= 5 min margin) -> .Near_Expiry -> needs lock.
	testing.expect(t, crl_write_creds(cfg, now_ms + 2 * 60 * 1000))
	st_near, _ := claude_oauth_token_state(cfg, false, false, now_ms, bypass_cache = true)
	testing.expect_value(t, st_near, Claude_Token_State.Near_Expiry)
	testing.expect(t, claude_refresh_needs_lock(cfg, false, false, now_ms, bypass_cache = true))

	// Already expired -> .Near_Expiry -> needs lock.
	testing.expect(t, crl_write_creds(cfg, now_ms - 60 * 1000))
	st_exp, _ := claude_oauth_token_state(cfg, false, false, now_ms, bypass_cache = true)
	testing.expect_value(t, st_exp, Claude_Token_State.Near_Expiry)
	testing.expect(t, claude_refresh_needs_lock(cfg, false, false, now_ms, bypass_cache = true))

	// 3. Keychain override takes precedence over disk file + verifies zeroing of raw buffer.
	testing.expect(t, crl_write_creds(cfg, now_ms - 1000)) // disk is expired
	@(static) seen_svc: string
	@(static) kc_raw_buf: []u8
	saved_kc := g_claude_refresh_keychain_override
	defer {
		g_claude_refresh_keychain_override = saved_kc
		delete(seen_svc)
		seen_svc = ""
		kc_raw_buf = nil
	}
	g_claude_refresh_keychain_override = proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool) {
		delete(seen_svc)
		seen_svc = strings.clone(service)
		raw := strings.clone(`{"claudeAiOauth":{"accessToken":"sk-ant-oat01-KEYCHAIN_SECRET_SENTINEL","expiresAt":1800003600000}}`, allocator)
		kc_raw_buf = transmute([]u8)raw
		return kc_raw_buf, true
	}
	st_kc, exp_kc := claude_oauth_token_state(cfg, false, false, now_ms, bypass_cache = true)
	testing.expect_value(t, st_kc, Claude_Token_State.Fresh)
	testing.expect_value(t, exp_kc, i64(1_800_003_600_000))
	testing.expect_value(t, seen_svc, remote_auth_claude_keychain_service(cfg))
	// Raw buffer returned by Keychain reader must be zeroed immediately!
	all_zero := len(kc_raw_buf) > 0
	for b in kc_raw_buf do if b != 0 { all_zero = false; break }
	testing.expect(t, all_zero, "keychain payload buffer must be zeroed in memory")

	// Default config dir uses plain "Claude Code-credentials" service name.
	_, _ = claude_oauth_token_state(cfg, true, false, now_ms, bypass_cache = true)
	testing.expect_value(t, seen_svc, "Claude Code-credentials")
}

@(test)
test_claude_refresh_account_keying_and_permissions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := crl_test_dir(t, "keying")
	defer _ = os.remove_all(root)

	home := fmt.tprintf("%s/home", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(home, context.temp_allocator))
	def_dir := fmt.tprintf("%s/.claude", home)

	// 1. Config dir precedence matches Claude Code & Zeron's config_dir_with.
	d0, is_def0 := claude_refresh_config_dir_with(nil, nil, home)
	testing.expect_value(t, d0, def_dir)
	testing.expect(t, is_def0)

	d1, is_def1 := claude_refresh_config_dir_with(nil, "", home)
	testing.expect_value(t, d1, def_dir)
	testing.expect(t, is_def1)

	d2, is_def2 := claude_refresh_config_dir_with(nil, "/custom/c", home)
	testing.expect_value(t, d2, "/custom/c")
	testing.expect(t, !is_def2)

	d3, is_def3 := claude_refresh_config_dir_with("/custom/s", "/custom/c", home)
	testing.expect_value(t, d3, "/custom/s")
	testing.expect(t, !is_def3)

	d4, is_def4 := claude_refresh_config_dir_with("", "/custom/c", home)
	testing.expect_value(t, d4, def_dir)
	testing.expect(t, is_def4)

	// 2. argv inspection: accounts_apply_argv env injection & non-OAuth detection.
	argv_slot := [?]cstring{
		"/usr/bin/env",
		"CLAUDE_SECURESTORAGE_CONFIG_DIR=/tmp/slot-a",
		"claude", "-p", nil,
	}
	da, is_def_a, non_oa := claude_refresh_config_dir_from_argv(argv_slot[:], home)
	testing.expect_value(t, da, "/tmp/slot-a")
	testing.expect(t, !is_def_a)
	testing.expect(t, !non_oa)

	argv_api := [?]cstring{
		"/usr/bin/env",
		"ANTHROPIC_API_KEY=sk-ant-test",
		"claude", "-p", nil,
	}
	_, _, non_oa2 := claude_refresh_config_dir_from_argv(argv_api[:], home)
	testing.expect(t, non_oa2, "ANTHROPIC_API_KEY disables OAuth refresh lock")

	// 3. Accounts_Store multi-account profiles produce distinct keys.
	s: Accounts_Store
	s.dir = strings.clone(fmt.tprintf("%s/diri", root))
	s.home = strings.clone(home)
	defer {
		accounts_clear(&s)
		delete(s.accounts)
		delete(s.diri1_done)
		delete(s.host_assigns)
		delete(s.dir)
		delete(s.home)
	}
	acc_def := accounts_new_entry(&s, .Claude, "Personal", builtin = true)
	acc_work := accounts_new_entry(&s, .Claude, "Work", builtin = false)
	dir_def, def_flag := claude_refresh_config_dir_for_account(&s, acc_def)
	dir_work, work_flag := claude_refresh_config_dir_for_account(&s, acc_work)
	testing.expect(t, def_flag)
	testing.expect(t, !work_flag)
	key_def := claude_refresh_account_key(dir_def)
	key_work := claude_refresh_account_key(dir_work)
	testing.expect(t, len(key_def) == 32 && len(key_work) == 32)
	testing.expect(t, key_def != key_work, "distinct Claude accounts must have distinct lock keys")

	// Trailing slash & symlink map to the same key.
	real_slot := fmt.tprintf("%s/slot-real", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(real_slot, context.temp_allocator))
	testing.expect_value(t, claude_refresh_account_key(real_slot), claude_refresh_account_key(fmt.tprintf("%s/", real_slot)))
	when ODIN_OS != .Windows {
		link_slot := fmt.tprintf("%s/slot-link", root)
		testing.expect(t, posix.symlink(
			strings.clone_to_cstring(real_slot, context.temp_allocator),
			strings.clone_to_cstring(link_slot, context.temp_allocator),
		) == .OK)
		testing.expect_value(t, claude_refresh_account_key(real_slot), claude_refresh_account_key(link_slot))
	}

	// 4. Lock dir 0700, lock file 0600, symlink refusal, and zero token bytes in lock file.
	locks_dir := fmt.tprintf("%s/locks", root)
	lock, out := claude_refresh_lock_try(real_slot, false, locks_dir)
	testing.expect_value(t, out, Claude_Lock_Try.Acquired)
	defer claude_refresh_lock_release(&lock)

	lpath := claude_refresh_lock_path(claude_refresh_account_key(real_slot), locks_dir)
	when ODIN_OS != .Windows {
		st_dir, st_file: posix.stat_t
		testing.expect(t, posix.stat(strings.clone_to_cstring(locks_dir, context.temp_allocator), &st_dir) == .OK)
		testing.expect(t, posix.stat(strings.clone_to_cstring(lpath, context.temp_allocator), &st_file) == .OK)
		dir_perm := st_dir.st_mode & (posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO)
		file_perm := st_file.st_mode & (posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO)
		testing.expect_value(t, dir_perm, posix.S_IRWXU)
		testing.expect_value(t, file_perm, posix.mode_t{.IRUSR, .IWUSR})

		// Symlink at lock file path is refused (O_NOFOLLOW).
		sym_slot := fmt.tprintf("%s/slot-sym", root)
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(sym_slot, context.temp_allocator))
		sym_lpath := claude_refresh_lock_path(claude_refresh_account_key(sym_slot), locks_dir)
		target := fmt.tprintf("%s/decoy", root)
		_ = crl_write_file(target, "decoy")
		testing.expect(t, posix.symlink(
			strings.clone_to_cstring(target, context.temp_allocator),
			strings.clone_to_cstring(sym_lpath, context.temp_allocator),
		) == .OK)
		_, sym_out := claude_refresh_lock_try(sym_slot, false, locks_dir)
		testing.expect_value(t, sym_out, Claude_Lock_Try.Unavailable)
	}
	// Lock file stays empty (zero credential leakage).
	if raw_l, rerr := os.read_entire_file_from_path(lpath, context.temp_allocator); rerr == nil {
		testing.expect_value(t, len(raw_l), 0)
	}
}

@(test)
test_claude_refresh_concurrent_same_vs_distinct_accounts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	claude_refresh_cache_clear()
	defer claude_refresh_cache_clear()

	root := crl_test_dir(t, "conc")
	defer _ = os.remove_all(root)
	locks_dir := fmt.tprintf("%s/locks", root)
	cfg_a := fmt.tprintf("%s/acct-a", root)
	cfg_b := fmt.tprintf("%s/acct-b", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg_a, context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg_b, context.temp_allocator))

	// Both accounts start with near-expiry tokens (60 s left < 5 min margin).
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	testing.expect(t, crl_write_creds(cfg_a, now_ms + 60 * 1000))
	testing.expect(t, crl_write_creds(cfg_b, now_ms + 60 * 1000))

	// 1. Distinct accounts never block each other.
	la, out_a := claude_refresh_lock_try(cfg_a, false, locks_dir)
	testing.expect_value(t, out_a, Claude_Lock_Try.Acquired)
	// Same account is contended while la is held.
	_, out_a2 := claude_refresh_lock_try(cfg_a, false, locks_dir)
	testing.expect_value(t, out_a2, Claude_Lock_Try.Busy)
	// Distinct account acquires immediately!
	lb, out_b := claude_refresh_lock_try(cfg_b, false, locks_dir)
	testing.expect_value(t, out_b, Claude_Lock_Try.Acquired)
	claude_refresh_lock_release(&lb)
	claude_refresh_lock_release(&la)

	// 2. 6 concurrent threads contending on Account A serialize the refresh:
	//    only 1 thread holds the lock at a time, refreshes the token once, and remaining
	//    threads see the refreshed Fresh token and proceed without re-refreshing!
	Worker_Shared :: struct {
		cfg_dir:       string,
		locks_dir:     string,
		mu:            sync.Mutex,
		active_inside: int,
		max_inside:    int,
		refresh_count: int,
		finished:      int,
	}
	shared := Worker_Shared{cfg_dir = cfg_a, locks_dir = locks_dir}

	worker_proc :: proc(th: ^thread.Thread) {
		defer free_all(context.temp_allocator)
		sh := (^Worker_Shared)(th.data)
		lock, got := claude_refresh_lock_acquire_blocking(sh.cfg_dir, false, false, timeout_ms = 5000, locks_dir_override = sh.locks_dir)
		if got {
			sync.mutex_lock(&sh.mu)
			sh.active_inside += 1
			if sh.active_inside > sh.max_inside do sh.max_inside = sh.active_inside
			sync.mutex_unlock(&sh.mu)

			// Re-check inside lock: refresh only if still near expiry.
			if claude_refresh_needs_lock(sh.cfg_dir, false, false, bypass_cache = true) {
				diri_sleep_ms(120) // simulate OAuth token refresh round-trip
				fresh_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000 + 2 * 60 * 60 * 1000
				_ = crl_write_creds(sh.cfg_dir, fresh_ms, "sk-ant-oat01-REFRESHED")
				sync.mutex_lock(&sh.mu)
				sh.refresh_count += 1
				sync.mutex_unlock(&sh.mu)
			}

			sync.mutex_lock(&sh.mu)
			sh.active_inside -= 1
			sync.mutex_unlock(&sh.mu)
			claude_refresh_lock_release(&lock)
		}
		sync.mutex_lock(&sh.mu)
		sh.finished += 1
		sync.mutex_unlock(&sh.mu)
	}

	N_WORKERS :: 6
	threads: [N_WORKERS]^thread.Thread
	for i in 0 ..< N_WORKERS {
		threads[i] = thread.create(worker_proc)
		threads[i].data = &shared
		thread.start(threads[i])
	}
	for i in 0 ..< N_WORKERS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	testing.expect_value(t, shared.finished, N_WORKERS)
	testing.expect_value(t, shared.max_inside, 1)
	testing.expect_value(t, shared.refresh_count, 1)

	// 3. Cross-process crash safety (POSIX): a separate child process holds flock; killing it
	//    with SIGKILL makes the kernel release the lock immediately (zero stale lock).
	when ODIN_OS != .Windows {
		cfg_crash := fmt.tprintf("%s/acct-crash", root)
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg_crash, context.temp_allocator))
		lpath := claude_refresh_lock_path(claude_refresh_account_key(cfg_crash), locks_dir)
		ready_file := fmt.tprintf("%s/locked.ready", root)
		holder_py := fmt.tprintf(
			"import fcntl, os, time\n" +
			"fd = os.open(%q, os.O_RDWR | os.O_CREAT, 0o600)\n" +
			"fcntl.flock(fd, fcntl.LOCK_EX)\n" +
			"open(%q, 'w').write('ok')\n" +
			"time.sleep(30)\n",
			lpath, ready_file,
		)
		argv := [?]cstring{"python3", "-c", strings.clone_to_cstring(holder_py, context.temp_allocator), nil}
		pid, out_fd, err_fd: i32 = -1, -1, -1
		if diri_proc_spawn_argv(raw_data(argv[:]), "", &pid, &out_fd, &err_fd) == 0 {
			defer {
				if out_fd >= 0 do diri_fd_close(out_fd)
				if err_fd >= 0 do diri_fd_close(err_fd)
			}
			deadline := diri_awake_ms() + 3000
			for !os.exists(ready_file) && diri_awake_ms() < deadline do diri_sleep_ms(15)
			if os.exists(ready_file) {
				_, busy_out := claude_refresh_lock_try(cfg_crash, false, locks_dir)
				testing.expect_value(t, busy_out, Claude_Lock_Try.Busy)

				// Hard-kill the holder process (simulates crash / SIGKILL).
				diri_proc_kill_group_hard(pid)
				reap_deadline := diri_awake_ms() + 2000
				ec: i32
				for diri_proc_wait_nonblock(pid, &ec) == 0 && diri_awake_ms() < reap_deadline do diri_sleep_ms(10)

				// OS released the flock immediately on process exit.
				l_after, after_out := claude_refresh_lock_try(cfg_crash, false, locks_dir)
				testing.expect_value(t, after_out, Claude_Lock_Try.Acquired)
				claude_refresh_lock_release(&l_after)
			} else {
				diri_proc_kill_group_hard(pid)
				ec: i32
				_ = diri_proc_wait_nonblock(pid, &ec)
			}
		}
	}
}

@(test)
test_claude_refresh_daemon_gate_parallel_launches :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	diri_posix_ignore_sigpipe()
	defer free_all(context.temp_allocator)
	claude_refresh_cache_clear()
	defer claude_refresh_cache_clear()

	root := crl_test_dir(t, "daemon-gate")
	defer _ = os.remove_all(root)

	locks_dir := fmt.tprintf("%s/locks", root)
	home := fmt.tprintf("%s/home", root)
	cfg_a := fmt.tprintf("%s/.claude", home)
	cfg_b := fmt.tprintf("%s/acct-b", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(home, context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg_a, context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg_b, context.temp_allocator))

	// Account A starts with an expired OAuth token; Account B starts near expiry too.
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	testing.expect(t, crl_write_creds(cfg_a, now_ms + 30 * 1000))
	testing.expect(t, crl_write_creds(cfg_b, now_ms + 30 * 1000))

	refresh_log := fmt.tprintf("%s/refresh.log", root)
	// Fake Claude script: reads stdin line; if its config dir's expiresAt is still within 5 min,
	// simulates a 180 ms OAuth refresh, logs one line, and writes a fresh expiresAt (+2h).
	// Then emits a stream-json result and exits cleanly.
	fake_bin := fmt.tprintf("%s/fake-claude.sh", root)
	fake_script := fmt.tprintf(
		"#!/bin/sh\n" +
		"cfg=\"${{CLAUDE_SECURESTORAGE_CONFIG_DIR:-%s}}\"\n" +
		"python3 - \"$cfg\" \"%s\" <<'PY'\n" +
		"import json, os, sys, time\n" +
		"cfg, log = sys.argv[1], sys.argv[2]\n" +
		"cred = os.path.join(cfg, '.credentials.json')\n" +
		"now_ms = int(time.time() * 1000)\n" +
		"need = True\n" +
		"if os.path.exists(cred):\n" +
		"    d = json.load(open(cred))\n" +
		"    if d.get('claudeAiOauth', {{}}).get('expiresAt', 0) > now_ms + 300000:\n" +
		"        need = False\n" +
		"if need:\n" +
		"    time.sleep(0.18)\n" +
		"    with open(log, 'a') as f: f.write(cfg + '\\n')\n" +
		"    tmp = cred + '.tmp.' + str(os.getpid())\n" +
		"    with open(tmp, 'w') as f:\n" +
		"        json.dump({{'claudeAiOauth': {{'accessToken': 'fresh', 'refreshToken': 'rt', 'expiresAt': now_ms + 7200000}}}}, f)\n" +
		"    os.replace(tmp, cred)\n" +
		"PY\n" +
		"printf '{{\"type\":\"result\",\"is_error\":false,\"result\":\"ok\"}}\\n'\n",
		cfg_a, refresh_log,
	)
	testing.expect(t, crl_write_exec(fake_bin, fake_script))

	saved_home := g_claude_refresh_home
	saved_bin := g_ask_agent_bin_override[.Claude]
	saved_accounts := g_accounts
	g_claude_refresh_home = home
	g_ask_agent_bin_override[.Claude] = fake_bin
	g_accounts = {}
	defer {
		g_claude_refresh_home = saved_home
		g_ask_agent_bin_override[.Claude] = saved_bin
		accounts_clear(&g_accounts)
		delete(g_accounts.accounts)
		delete(g_accounts.diri1_done)
		delete(g_accounts.host_assigns)
		g_accounts = saved_accounts
	}

	d: Daemon
	d.listen_fd = -1
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	d.refresh_gate.locks_dir = locks_dir
	d.refresh_gate.hold_max_ms = 5000
	d.refresh_gate.wait_max_ms = 5000
	store_state_init(&d.state)
	defer crl_daemon_cleanup(&d)

	// Create 6 threads on Account A (default login).
	for i in 0 ..< 6 {
		append(&d.state.threads, Store_Thread{
			id       = fmt.aprintf("t-a-%d", i),
			title    = fmt.aprintf("Thread A %d", i),
			model_id = strings.clone("claude-opus-5-5"),
		})
	}
	// Plus 1 thread we'll stop while gated, and 1 thread for Account B.
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-stop-gated"),
		title    = strings.clone("Stop Gated"),
		model_id = strings.clone("claude-opus-5-5"),
	})
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-acct-b"),
		title    = strings.clone("Thread B"),
		model_id = strings.clone("claude-opus-5-5"),
	})

	spec := model_spec_by_id("claude-opus-5-5")

	// Launch 7 parallel turns on Account A in a single burst: must NEVER block the daemon loop!
	t0 := diri_awake_ms()
	for i in 0 ..< 7 {
		daemon_launch_thread_turn(&d, i, spec, "hello", root, nil, false, defer_sync = true)
	}
	burst_ms := diri_awake_ms() - t0
	testing.expectf(t, burst_ms < 500, "burst launch must not block daemon loop (took %dms)", burst_ms)
	// Strictly 1 job launched immediately for Account A; the other 6 wait in d.refresh_gate.pending!
	testing.expect_value(t, len(d.jobs), 1)
	testing.expect_value(t, len(d.refresh_gate.pending), 6)

	// While Account A is contended, launching a turn on Account B must spawn IMMEDIATELY in parallel!
	acc_b := accounts_new_entry(&g_accounts, .Claude, "Account B", builtin = false)
	acc_b.store = strings.clone(cfg_b)
	acc_b.has_login = true
	replace_str(&g_accounts.active[.Claude], acc_b.id)
	daemon_launch_thread_turn(&d, 7, spec, "hello from B", root, nil, false, defer_sync = true)
	testing.expect_value(t, len(d.jobs), 2) // Account A #0 + Account B #7 running concurrently!
	testing.expect_value(t, len(d.refresh_gate.pending), 6)

	// Speculative prewarm while Account B is contended must be skipped cleanly (no extra process).
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	pw_obj := make(json.Object, 4, context.temp_allocator)
	pw_obj["thread_id"] = json.String("t-9999-c1")
	pw_obj["model_id"] = json.String("claude-opus-5-5")
	pw_obj["cwd"] = json.String(root)
	daemon_handle_prewarm(&d, pw_obj)
	testing.expect(t, !d.prewarm.active, "prewarm skips while account refresh lock is contended")

	// Stopping a gated thread cancels its pending launch cleanly without spawning it.
	daemon_stop_thread(&d, "t-stop-gated")
	testing.expect_value(t, len(d.refresh_gate.pending), 5)
	testing.expect(t, !d.state.threads[6].running, "stopped gated thread is no longer running")

	// Pump daemon loop until all active jobs and pending launches complete!
	deadline := diri_awake_ms() + 8000
	for (len(d.jobs) > 0 || len(d.refresh_gate.pending) > 0) && diri_awake_ms() < deadline {
		daemon_poll_jobs(&d)
		claude_refresh_gate_tick(&d)
		diri_sleep_ms(15)
	}
	testing.expect_value(t, len(d.jobs), 0)
	testing.expect_value(t, len(d.refresh_gate.pending), 0)

	// Every non-stopped thread received "ok" from fake Claude!
	for i in 0 ..< 6 {
		th := &d.state.threads[i]
		testing.expect(t, !th.running)
		testing.expect_value(t, th.messages[len(th.messages) - 1].text, "ok")
	}
	testing.expect_value(t, d.state.threads[7].messages[len(d.state.threads[7].messages) - 1].text, "ok")

	// Verify each account refreshed STRICTLY ONCE (zero refresh-token race!).
	raw_log, rerr := os.read_entire_file_from_path(refresh_log, context.temp_allocator)
	testing.expect(t, rerr == nil, "refresh log written")
	count_a, count_b := 0, 0
	rest := string(raw_log)
	for line in strings.split_lines_iterator(&rest) {
		tr := strings.trim_space(line)
		if tr == cfg_a do count_a += 1
		else if tr == cfg_b do count_b += 1
	}
	testing.expect_value(t, count_a, 1)
	testing.expect_value(t, count_b, 1)
}

@(test)
test_claude_refresh_stale_timeout_deferred_kill_and_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	claude_refresh_cache_clear()
	defer claude_refresh_cache_clear()

	root := crl_test_dir(t, "stale")
	defer _ = os.remove_all(root)
	locks_dir := fmt.tprintf("%s/locks", root)
	cfg := fmt.tprintf("%s/cfg", root)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(cfg, context.temp_allocator))

	// 1. External .oauth_refresh.lock and legacy <real>.lock: live blocks, stale (> 20s) ignored.
	ext_paths := claude_refresh_external_lock_paths(cfg)
	testing.expect(t, strings.has_suffix(ext_paths[0], "/.oauth_refresh.lock"))
	testing.expect(t, strings.has_suffix(ext_paths[1], ".lock"))
	testing.expect(t, !claude_refresh_in_flight(cfg))

	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(ext_paths[0], context.temp_allocator))
	testing.expect(t, claude_refresh_in_flight(cfg))
	_, busy_ext := claude_refresh_lock_try(cfg, false, locks_dir)
	testing.expect_value(t, busy_ext, Claude_Lock_Try.Busy)

	when ODIN_OS != .Windows {
		testing.expect(t, crl_age_path(ext_paths[0], 35))
		testing.expect(t, !claude_refresh_in_flight(cfg), "stale .oauth_refresh.lock (>20s) must be ignored")
		_ = os.remove_all(ext_paths[0])

		// Legacy lock path also honored while live, ignored when stale.
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(ext_paths[1], context.temp_allocator))
		testing.expect(t, claude_refresh_in_flight(cfg))
		testing.expect(t, crl_age_path(ext_paths[1], 35))
		testing.expect(t, !claude_refresh_in_flight(cfg))
		_ = os.remove_all(ext_paths[1])
	} else {
		_ = os.remove_all(ext_paths[0])
	}

	// 2. Bounded timeout fallback: stuck lock never deadlocks blocking callers.
	held, h_out := claude_refresh_lock_try(cfg, false, locks_dir)
	testing.expect_value(t, h_out, Claude_Lock_Try.Acquired)
	t0 := diri_awake_ms()
	l_to, got_to := claude_refresh_lock_acquire_blocking(cfg, false, false, timeout_ms = 120, locks_dir_override = locks_dir)
	elapsed := diri_awake_ms() - t0
	testing.expect(t, !got_to && !l_to.active, "timeout fails open cleanly")
	testing.expect(t, elapsed >= 100 && elapsed < 1500, "bounded wait duration respected")
	claude_refresh_lock_release(&held)

	// 3. Deferred kill protects a running child while .oauth_refresh.lock is live, then kills once cleared.
	when ODIN_OS != .Windows {
		d: Daemon
		d.listen_fd = -1
		d.refresh_gate.settle_max_ms = 2000
		defer {
			claude_refresh_gate_destroy(&d)
			deadline := diri_awake_ms() + 2000
			for len(d.reap_pids) > 0 && diri_awake_ms() < deadline {
				ec: i32
				if diri_proc_wait_nonblock(d.reap_pids[0], &ec) != 0 do ordered_remove(&d.reap_pids, 0)
				else do diri_sleep_ms(10)
			}
			delete(d.reap_pids); delete(d.reap_hard)
		}
		argv := [?]cstring{"/bin/sleep", "30", nil}
		pid, ofd, efd: i32 = -1, -1, -1
		testing.expect_value(t, diri_proc_spawn_argv(raw_data(argv[:]), "", &pid, &ofd, &efd), i32(0))
		defer {
			if ofd >= 0 do diri_fd_close(ofd)
			if efd >= 0 do diri_fd_close(efd)
		}
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(ext_paths[0], context.temp_allocator))
		testing.expect(t, claude_refresh_defer_kill(&d, pid, cfg))
		testing.expect_value(t, len(d.refresh_gate.deferred_kills), 1)
		claude_refresh_gate_tick(&d)
		ec: i32
		testing.expect_value(t, diri_proc_wait_nonblock(pid, &ec), i32(0)) // still alive mid-refresh!

		_ = os.remove_all(ext_paths[0])
		claude_refresh_gate_tick(&d)
		testing.expect_value(t, len(d.refresh_gate.deferred_kills), 0)
		// Wait for child to exit after SIGTERM.
		deadline := diri_awake_ms() + 2000
		alive := true
		for diri_awake_ms() < deadline {
			if diri_proc_wait_nonblock(pid, &ec) != 0 {
				alive = false
				break
			}
			diri_sleep_ms(10)
		}
		testing.expect(t, !alive, "deferred kill executed once external lock cleared")
	}

	// 4. Zero heap memory leaks across lock acquire/release + gate enqueue/cancel/destroy.
	claude_refresh_cache_clear()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		l, o := claude_refresh_lock_try(cfg, false, locks_dir)
		testing.expect_value(t, o, Claude_Lock_Try.Acquired)
		claude_refresh_lock_release(&l)

		d_mem: Daemon
		d_mem.refresh_gate.locks_dir = locks_dir
		cargv := [?]cstring{"claude", "-p", nil}
		claude_refresh_gate_enqueue_turn(
			&d_mem, "key-1", cfg, false, "t-mem", 1, Model_Spec{id = "claude-opus-5-5", provider = .Claude},
			"ex", "acct", "tk", "hello", root, []string{"/tmp/a.png"}, 0, 100, true, cargv[:],
		)
		claude_refresh_gate_enqueue_title(&d_mem, "key-1", cfg, false, "t-mem", "title prompt", root, cargv[:])
		claude_refresh_gate_enqueue_bg_compact(&d_mem, "key-1", cfg, false, "t-mem", Bg_Compact_Cut{source_sid = "s1", cut_uuid = "u1"}, root, 100, 2, cargv[:])
		claude_refresh_gate_enqueue_side_ask(&d_mem, "key-1", cfg, false, "t-mem", "side-1", root, cargv[:])
		claude_refresh_gate_enqueue_suggest(&d_mem, "key-1", cfg, false, "t-mem", 1, "prompt", root, cargv[:])
		claude_refresh_gate_destroy(&d_mem)
		claude_refresh_cache_clear()
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

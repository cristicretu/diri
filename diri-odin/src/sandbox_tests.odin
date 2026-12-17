package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

SANDBOX_PNG_OUT :: #config(SANDBOX_PNG_OUT, "")

@(private = "file")
sb_test_env_save :: proc(key: string, allocator := context.allocator) -> (val: string, set: bool) {
	return os.lookup_env(key, allocator)
}

@(private = "file")
sb_test_env_restore :: proc(key, val: string, set: bool) {
	if set {
		_ = os.set_env(key, val)
		delete(val)
	} else {
		_ = os.unset_env(key)
	}
}

@(private = "file")
sb_test_write_shim :: proc(path, body: string) -> bool {
	if os.write_entire_file(path, transmute([]u8)body) != nil do return false
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), posix.S_IRWXU)
	}
	return true
}

@(test)
test_sandbox_validation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Sandbox IDs
	testing.expect(t, sandbox_is_valid_id("diri-sb-a1b2c3d4"))
	testing.expect(t, sandbox_is_valid_id("default-container"))
	testing.expect(t, sandbox_is_valid_id("sb_1.2"))
	testing.expect(t, !sandbox_is_valid_id(""))
	testing.expect(t, !sandbox_is_valid_id("-flag"))
	testing.expect(t, !sandbox_is_valid_id(".hidden"))
	testing.expect(t, !sandbox_is_valid_id("a..b"))
	testing.expect(t, !sandbox_is_valid_id("id;rm -rf /"))
	testing.expect(t, !sandbox_is_valid_id("id with space"))
	testing.expect(t, !sandbox_is_valid_id("id\nbad"))

	// OCI images & Tart VM template names
	testing.expect(t, sandbox_is_valid_image("ubuntu:24.04"))
	testing.expect(t, sandbox_is_valid_image("node:22-bookworm"))
	testing.expect(t, sandbox_is_valid_image("ghcr.io/cirruslabs/macos-sequoia-base:latest"))
	testing.expect(t, sandbox_is_valid_image("macos-sequoia-base"))
	testing.expect(t, sandbox_is_valid_image("registry.example.com:5000/org/img@sha256:abcdef0123456789"))
	testing.expect(t, !sandbox_is_valid_image(""))
	testing.expect(t, !sandbox_is_valid_image("--privileged"))
	testing.expect(t, !sandbox_is_valid_image("-v"))
	testing.expect(t, !sandbox_is_valid_image("../escape"))
	testing.expect(t, !sandbox_is_valid_image("org/../img"))
	testing.expect(t, !sandbox_is_valid_image("org//img"))
	testing.expect(t, !sandbox_is_valid_image("/abs/path"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu;id"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu$(whoami)"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu`id`"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu|cat"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu 24.04"))
	testing.expect(t, !sandbox_is_valid_image("ubuntu:24.04\x07"))

	// Mount paths
	testing.expect(t, sandbox_is_valid_mount_path("/Users/dev/project"))
	testing.expect(t, sandbox_is_valid_mount_path("/tmp/diri-worktree-1"))
	testing.expect(t, !sandbox_is_valid_mount_path(""))
	testing.expect(t, !sandbox_is_valid_mount_path("relative/path"))
	testing.expect(t, !sandbox_is_valid_mount_path("-/leading-dash"))
	testing.expect(t, !sandbox_is_valid_mount_path("/Users/dev/../etc/passwd"))
	testing.expect(t, !sandbox_is_valid_mount_path("/tmp/host:/etc"))
	testing.expect(t, !sandbox_is_valid_mount_path("/tmp/a;rm -rf /"))
	testing.expect(t, !sandbox_is_valid_mount_path("/tmp/a$(id)"))
	testing.expect(t, !sandbox_is_valid_mount_path("/tmp/a\nb"))

	// CPUs & memory
	testing.expect(t, sandbox_is_valid_cpus(1))
	testing.expect(t, sandbox_is_valid_cpus(64))
	testing.expect(t, !sandbox_is_valid_cpus(0))
	testing.expect(t, !sandbox_is_valid_cpus(-2))
	testing.expect(t, !sandbox_is_valid_cpus(65))

	testing.expect(t, sandbox_is_valid_memory("4G"))
	testing.expect(t, sandbox_is_valid_memory("8GiB"))
	testing.expect(t, sandbox_is_valid_memory("2048M"))
	testing.expect(t, !sandbox_is_valid_memory("0G"))
	testing.expect(t, !sandbox_is_valid_memory("-4G"))
	testing.expect(t, !sandbox_is_valid_memory("4T"))
	testing.expect(t, !sandbox_is_valid_memory("4G;id"))

	mb1, ok1 := sandbox_memory_to_mb("4G")
	testing.expect(t, ok1 && mb1 == 4096)
	mb2, ok2 := sandbox_memory_to_mb("2048M")
	testing.expect(t, ok2 && mb2 == 2048)
	_, ok3 := sandbox_memory_to_mb("128M")
	testing.expect(t, !ok3)

	// Agent argv
	testing.expect(t, sandbox_is_valid_agent_argv([]string{"claude", "--help"}))
	testing.expect(t, !sandbox_is_valid_agent_argv([]string{}))
	testing.expect(t, !sandbox_is_valid_agent_argv([]string{""}))
	testing.expect(t, !sandbox_is_valid_agent_argv([]string{"claude", "a\x00b"}))
}

@(test)
test_sandbox_argv_builders :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prof := Sandbox_Profile{
		id            = "p1",
		name          = "Ubuntu 24.04",
		runtime       = .Apple_Container,
		image         = "ubuntu:24.04",
		cpus          = 4,
		memory        = "4G",
		allow_network = true,
	}

	// 1. Apple Container with network enabled
	argv, ok := sandbox_build_launch_argv("/usr/local/bin/container", "diri-sb-11223344", "/tmp/wt-repo", &prof, []string{"claude", "--model", "opus"})
	defer sandbox_argv_free(argv)
	testing.expect(t, ok)
	expected_net := []string{
		"/usr/local/bin/container", "run", "--rm", "-i",
		"--name", "diri-sb-11223344",
		"--cpus", "4",
		"--memory", "4G",
		"-v", "/tmp/wt-repo:/workspace",
		"-w", "/workspace",
		"ubuntu:24.04",
		"claude", "--model", "opus",
	}
	testing.expect_value(t, len(argv), len(expected_net))
	if len(argv) == len(expected_net) {
		for e, i in expected_net do testing.expect_value(t, argv[i], e)
	}

	// 2. Apple Container offline (--network none)
	prof.allow_network = false
	argv_off, ok_off := sandbox_build_launch_argv("/usr/local/bin/container", "diri-sb-11223344", "/tmp/wt-repo", &prof, []string{"/bin/sh"})
	defer sandbox_argv_free(argv_off)
	testing.expect(t, ok_off)
	expected_off := []string{
		"/usr/local/bin/container", "run", "--rm", "-i",
		"--name", "diri-sb-11223344",
		"--cpus", "4",
		"--memory", "4G",
		"--network", "none",
		"-v", "/tmp/wt-repo:/workspace",
		"-w", "/workspace",
		"ubuntu:24.04",
		"/bin/sh",
	}
	testing.expect_value(t, len(argv_off), len(expected_off))
	if len(argv_off) == len(expected_off) {
		for e, i in expected_off do testing.expect_value(t, argv_off[i], e)
	}

	// 3. Rejects flag injection / path traversal
	bad_prof := prof
	bad_prof.image = "--privileged"
	_, bad1 := sandbox_build_launch_argv("/usr/local/bin/container", "diri-sb-11223344", "/tmp/wt", &bad_prof, []string{"/bin/sh"})
	testing.expect(t, !bad1)
	_, bad2 := sandbox_build_launch_argv("/usr/local/bin/container", "diri-sb-11223344", "/tmp/../etc", &prof, []string{"/bin/sh"})
	testing.expect(t, !bad2)
	_, bad3 := sandbox_build_launch_argv("-evil", "diri-sb-11223344", "/tmp/wt", &prof, []string{"/bin/sh"})
	testing.expect(t, !bad3)

	// 4. Apple Container stop & rm
	cstop, cs_ok := sandbox_build_container_stop_argv("/usr/local/bin/container", "diri-sb-11223344")
	defer sandbox_argv_free(cstop)
	testing.expect(t, cs_ok && len(cstop) == 3 && cstop[1] == "stop" && cstop[2] == "diri-sb-11223344")

	crm, cr_ok := sandbox_build_container_rm_argv("/usr/local/bin/container", "diri-sb-11223344")
	defer sandbox_argv_free(crm)
	testing.expect(t, cr_ok && len(crm) == 4 && crm[1] == "rm" && crm[2] == "--force" && crm[3] == "diri-sb-11223344")

	// 5. Tart VM clone, set, run, exec, stop, delete
	tprof := Sandbox_Profile{
		id            = "t1",
		name          = "macOS Sequoia",
		runtime       = .Tart_VM,
		image         = "macos-sequoia-base",
		cpus          = 6,
		memory        = "8G",
		allow_network = true,
	}
	tclone, tc_ok := sandbox_build_tart_clone_argv("/opt/homebrew/bin/tart", tprof.image, "diri-sb-deadbeef")
	defer sandbox_argv_free(tclone)
	testing.expect(t, tc_ok && len(tclone) == 4 && tclone[1] == "clone" && tclone[2] == "macos-sequoia-base" && tclone[3] == "diri-sb-deadbeef")

	tset, ts_ok := sandbox_build_tart_set_argv("/opt/homebrew/bin/tart", "diri-sb-deadbeef", tprof.cpus, tprof.memory)
	defer sandbox_argv_free(tset)
	testing.expect(t, ts_ok && len(tset) == 7 && tset[3] == "--cpu" && tset[4] == "6" && tset[5] == "--memory" && tset[6] == "8192")

	trun, tr_ok := sandbox_build_tart_run_argv("/opt/homebrew/bin/tart", "diri-sb-deadbeef", "/tmp/wt-repo")
	defer sandbox_argv_free(trun)
	testing.expect(t, tr_ok && len(trun) == 5 && trun[2] == "--no-graphics" && trun[3] == "--dir=workspace:/tmp/wt-repo" && trun[4] == "diri-sb-deadbeef")

	texec, te_ok := sandbox_build_launch_argv("/opt/homebrew/bin/tart", "diri-sb-deadbeef", "/tmp/wt-repo", &tprof, []string{"codex"})
	defer sandbox_argv_free(texec)
	testing.expect(t, te_ok && len(texec) == 4 && texec[1] == "exec" && texec[2] == "diri-sb-deadbeef" && texec[3] == "codex")

	tstop, tst_ok := sandbox_build_tart_stop_argv("/opt/homebrew/bin/tart", "diri-sb-deadbeef")
	defer sandbox_argv_free(tstop)
	testing.expect(t, tst_ok && len(tstop) == 3 && tstop[1] == "stop")

	tdel, td_ok := sandbox_build_tart_delete_argv("/opt/homebrew/bin/tart", "diri-sb-deadbeef")
	defer sandbox_argv_free(tdel)
	testing.expect(t, td_ok && len(tdel) == 3 && tdel[1] == "delete")
}

@(test)
test_sandbox_fake_shims_and_probing :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved_c_val, saved_c_set := sb_test_env_save("DIRI_CONTAINER_BIN")
	saved_t_val, saved_t_set := sb_test_env_save("DIRI_TART_BIN")
	saved_plat := g_sandbox_platform_override
	defer {
		sb_test_env_restore("DIRI_CONTAINER_BIN", saved_c_val, saved_c_set)
		sb_test_env_restore("DIRI_TART_BIN", saved_t_val, saved_t_set)
		g_sandbox_platform_override = saved_plat
	}
	g_sandbox_platform_override = 1

	root := fmt.aprintf("%s/../build/test-homes/sb-probe-%d", #directory, os.get_pid())
	wl_remove_tree(root)
	_ = os.make_directory_all(root)
	defer { wl_remove_tree(root); delete(root) }

	c_shim := fmt.aprintf("%s/fake-container", root)
	t_shim := fmt.aprintf("%s/fake-tart", root)
	defer { delete(c_shim); delete(t_shim) }

	testing.expect(t, sb_test_write_shim(c_shim, "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  echo 'container CLI version 0.4.1 (build 2026)'\n  exit 0\nfi\nexit 0\n"))
	testing.expect(t, sb_test_write_shim(t_shim, "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  echo '2.24.0'\n  exit 0\nfi\nif [ \"$1\" = \"list\" ]; then\n  echo '[{\"Source\":\"local\",\"Name\":\"macos-sequoia-base\",\"Size\":50,\"State\":\"stopped\"},{\"Source\":\"oci\",\"Name\":\"ghcr.io/cirruslabs/ubuntu:latest\",\"Size\":12,\"State\":\"running\"},{\"Source\":\"local\",\"Name\":\"../evil\",\"Size\":1,\"State\":\"stopped\"}]'\n  exit 0\nfi\nexit 0\n"))

	// 1. Both runtimes installed
	_ = os.set_env("DIRI_CONTAINER_BIN", c_shim)
	_ = os.set_env("DIRI_TART_BIN", t_shim)

	st_c := sandbox_probe_runtime(.Apple_Container)
	defer sandbox_status_destroy(&st_c)
	testing.expect(t, st_c.installed)
	testing.expect_value(t, st_c.version, "0.4.1")

	st_t := sandbox_probe_runtime(.Tart_VM)
	defer sandbox_status_destroy(&st_t)
	testing.expect(t, st_t.installed)
	testing.expect_value(t, st_t.version, "2.24.0")

	imgs, list_ok := sandbox_tart_list(st_t.bin_path)
	defer sandbox_tart_images_destroy(&imgs)
	testing.expect(t, list_ok)
	testing.expect_value(t, len(imgs), 2) // "../evil" rejected by validation!
	if len(imgs) == 2 {
		testing.expect_value(t, imgs[0].name, "macos-sequoia-base")
		testing.expect_value(t, imgs[0].size, "50G")
		testing.expect_value(t, imgs[0].state, "stopped")
		testing.expect_value(t, imgs[1].name, "ghcr.io/cirruslabs/ubuntu:latest")
		testing.expect_value(t, imgs[1].state, "running")
	}

	// Tabular `tart list` parsing fallback
	tab := sandbox_tart_list_parse("Source Name Disk Size State\nlocal macos-sonoma 50 28 stopped\noci ghcr.io/cirruslabs/macos:15 60 32 running\nlocal --badflag 10 10 stopped\n")
	defer sandbox_tart_images_destroy(&tab)
	testing.expect_value(t, len(tab), 2)
	if len(tab) == 2 {
		testing.expect_value(t, tab[0].name, "macos-sonoma")
		testing.expect_value(t, tab[1].name, "ghcr.io/cirruslabs/macos:15")
		testing.expect_value(t, tab[1].state, "running")
	}

	// 2. Only Apple Container installed
	_ = os.set_env("DIRI_TART_BIN", "")
	st_c2 := sandbox_probe_runtime(.Apple_Container)
	defer sandbox_status_destroy(&st_c2)
	st_t2 := sandbox_probe_runtime(.Tart_VM)
	defer sandbox_status_destroy(&st_t2)
	testing.expect(t, st_c2.installed)
	testing.expect(t, !st_t2.installed)

	// 3. Neither runtime installed
	_ = os.set_env("DIRI_CONTAINER_BIN", "")
	st_c3 := sandbox_probe_runtime(.Apple_Container)
	defer sandbox_status_destroy(&st_c3)
	testing.expect(t, !st_c3.installed)

	// 4. Unsupported platform (Linux / Windows simulation)
	_ = os.set_env("DIRI_CONTAINER_BIN", c_shim)
	g_sandbox_platform_override = -1
	testing.expect(t, !sandbox_platform_supported())
	st_u := sandbox_probe_runtime(.Apple_Container)
	defer sandbox_status_destroy(&st_u)
	testing.expect(t, !st_u.installed)
}

@(test)
test_sandbox_config_persistence_and_permissions :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	root := fmt.aprintf("%s/../build/test-homes/sb-cfg-%d", #directory, os.get_pid())
	wl_remove_tree(root)
	_ = os.make_directory_all(root)
	defer { wl_remove_tree(root); delete(root) }

	cfg_path := fmt.aprintf("%s/.diri-odin/sandboxes.json", root)
	defer delete(cfg_path)

	// Missing file seeds defaults cleanly.
	cfg: Sandbox_Config
	defer sandbox_config_destroy(&cfg)
	loaded := sandbox_config_load_from(cfg_path, &cfg)
	testing.expect(t, !loaded)
	testing.expect_value(t, len(cfg.profiles), 3)
	testing.expect(t, cfg.auto_cleanup)

	// Upsert validation rejects invalid inputs.
	_, err1 := sandbox_upsert_profile(&cfg, "", "Bad", .Apple_Container, "--privileged", 4, "4G", true)
	testing.expect(t, len(err1) > 0)
	_, err2 := sandbox_upsert_profile(&cfg, "", "Bad", .Apple_Container, "ubuntu:24.04", 0, "4G", true)
	testing.expect(t, len(err2) > 0)
	_, err3 := sandbox_upsert_profile(&cfg, "", "Bad", .Apple_Container, "ubuntu:24.04", 4, "99Z", true)
	testing.expect(t, len(err3) > 0)

	// Add a custom offline profile and register an instance.
	pid, err_ok := sandbox_upsert_profile(&cfg, "", "Rust Offline", .Apple_Container, "rust:1.95-bookworm", 6, "8G", false)
	testing.expect_value(t, err_ok, "")
	testing.expect(t, len(pid) > 0)
	testing.expect(t, sandbox_select_profile(&cfg, pid))
	cfg.auto_cleanup = false
	testing.expect(t, sandbox_register_instance(&cfg, Sandbox_Instance{
		sandbox_id   = "diri-sb-aabbccdd",
		session_id   = "term-1",
		profile_id   = pid,
		profile_name = "Rust Offline",
		runtime      = .Apple_Container,
		image        = "rust:1.95-bookworm",
		worktree_dir = "/tmp/wt-1",
		repo_path    = "/tmp/repo",
		branch       = "main",
		running      = true,
	}))

	testing.expect(t, sandbox_config_save_to(cfg_path, &cfg))

	// Verify 0600 permissions on sandboxes.json.
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		st_buf: posix.stat_t
		testing.expect(t, posix.stat(strings.clone_to_cstring(cfg_path, context.temp_allocator), &st_buf) == .OK)
		testing.expect_value(t, posix.mode_number(st_buf.st_mode) & 0o777, u32(0o600))
	}

	// Roundtrip load verifies all fields.
	cfg2: Sandbox_Config
	defer sandbox_config_destroy(&cfg2)
	testing.expect(t, sandbox_config_load_from(cfg_path, &cfg2))
	testing.expect_value(t, cfg2.selected_profile, pid)
	testing.expect(t, !cfg2.auto_cleanup)
	testing.expect_value(t, len(cfg2.profiles), 4)
	testing.expect_value(t, len(cfg2.instances), 1)
	if p := sandbox_find_profile(&cfg2, pid); testing.expect(t, p != nil) {
		testing.expect_value(t, p.name, "Rust Offline")
		testing.expect_value(t, p.image, "rust:1.95-bookworm")
		testing.expect_value(t, p.cpus, 6)
		testing.expect_value(t, p.memory, "8G")
		testing.expect(t, !p.allow_network)
	}
	if len(cfg2.instances) == 1 {
		testing.expect_value(t, cfg2.instances[0].sandbox_id, "diri-sb-aabbccdd")
		testing.expect_value(t, cfg2.instances[0].session_id, "term-1")
		testing.expect_value(t, cfg2.instances[0].branch, "main")
	}

	// Edit existing profile & remove selected profile falls back to profiles[0].
	_, err_edit := sandbox_upsert_profile(&cfg2, pid, "Rust Updated", .Apple_Container, "rust:1.95", 8, "12G", true)
	testing.expect_value(t, err_edit, "")
	if p := sandbox_find_profile(&cfg2, pid); testing.expect(t, p != nil) {
		testing.expect_value(t, p.name, "Rust Updated")
		testing.expect(t, p.allow_network)
	}
	testing.expect(t, sandbox_remove_profile(&cfg2, pid))
	testing.expect_value(t, len(cfg2.profiles), 3)
	testing.expect_value(t, cfg2.selected_profile, cfg2.profiles[0].id)

	// Malformed JSON falls back safely to defaults.
	cfg_bad: Sandbox_Config
	defer sandbox_config_destroy(&cfg_bad)
	sandbox_config_parse("{not valid json", &cfg_bad)
	testing.expect_value(t, len(cfg_bad.profiles), 3)
}

@(test)
test_sandbox_lifecycle_and_archive_cleanup :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved_home := test_home_save()
	saved_c_val, saved_c_set := sb_test_env_save("DIRI_CONTAINER_BIN")
	saved_t_val, saved_t_set := sb_test_env_save("DIRI_TART_BIN")
	saved_plat := g_sandbox_platform_override
	defer {
		test_home_restore(saved_home)
		sb_test_env_restore("DIRI_CONTAINER_BIN", saved_c_val, saved_c_set)
		sb_test_env_restore("DIRI_TART_BIN", saved_t_val, saved_t_set)
		g_sandbox_platform_override = saved_plat
	}
	g_sandbox_platform_override = 1

	home_raw := fmt.tprintf("%s/../build/test-homes/sb-life-%d", #directory, os.get_pid())
	home, _ := filepath.clean(home_raw, context.allocator)
	wl_remove_tree(home)
	data_dir := fmt.aprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(fmt.tprintf("%s/worktrees", data_dir))
	prev_data_dir := g_test_data_dir
	g_test_data_dir = data_dir
	defer { g_test_data_dir = prev_data_dir; wl_remove_tree(home); delete(data_dir); delete(home) }
	_ = os.set_env("HOME", home)

	log_path := fmt.aprintf("%s/calls.log", home)
	c_shim := fmt.aprintf("%s/fake-container", home)
	t_shim := fmt.aprintf("%s/fake-tart", home)
	wt_dir := fmt.aprintf("%s/.diri-odin/worktrees/sb-wt-test", home)
	outside_dir := fmt.aprintf("%s/main-checkout", home)
	defer { delete(log_path); delete(c_shim); delete(t_shim); delete(wt_dir); delete(outside_dir) }

	_ = os.make_directory_all(wt_dir)
	_ = os.make_directory_all(outside_dir)

	shim_body := fmt.tprintf("#!/bin/sh\nprintf '%%s %%s\\n' \"$0\" \"$*\" >> '%s'\nexit 0\n", log_path)
	testing.expect(t, sb_test_write_shim(c_shim, shim_body))
	testing.expect(t, sb_test_write_shim(t_shim, shim_body))
	_ = os.set_env("DIRI_CONTAINER_BIN", c_shim)
	_ = os.set_env("DIRI_TART_BIN", t_shim)

	// 1. Tart VM prepare runs clone + set + run via direct-exec.
	tprof := Sandbox_Profile{
		id            = "t-1",
		name          = "macOS Sequoia",
		runtime       = .Tart_VM,
		image         = "macos-sequoia-base",
		cpus          = 4,
		memory        = "8G",
		allow_network = true,
	}
	testing.expect(t, sandbox_prepare_tart_vm(t_shim, "diri-sb-99887766", wt_dir, &tprof))

	// 2. Worktree cleanup refuses to delete paths outside ~/.diri-odin/worktrees/.
	testing.expect(t, !sandbox_cleanup_worktree("", outside_dir))
	testing.expect(t, os.exists(outside_dir))

	// 3. Register both container + Tart instances for session "sess-42", then clean up on archive.
	cfg: Sandbox_Config
	defer sandbox_config_destroy(&cfg)
	sandbox_config_seed_defaults(&cfg)
	testing.expect(t, sandbox_register_instance(&cfg, Sandbox_Instance{
		sandbox_id   = "diri-sb-11112222",
		session_id   = "sess-42",
		profile_id   = "default-container",
		profile_name = "Ubuntu 24.04",
		runtime      = .Apple_Container,
		image        = "ubuntu:24.04",
		worktree_dir = wt_dir,
		branch       = "main",
		running      = true,
	}))
	testing.expect(t, sandbox_register_instance(&cfg, Sandbox_Instance{
		sandbox_id   = "diri-sb-99887766",
		session_id   = "sess-42",
		profile_id   = "default-tart",
		profile_name = "macOS Sequoia",
		runtime      = .Tart_VM,
		image        = "macos-sequoia-base",
		running      = true,
	}))
	testing.expect(t, sandbox_register_instance(&cfg, Sandbox_Instance{
		sandbox_id   = "diri-sb-other999",
		session_id   = "sess-99",
		profile_id   = "default-container",
		profile_name = "Ubuntu 24.04",
		runtime      = .Apple_Container,
		image        = "ubuntu:24.04",
		running      = true,
	}))

	removed := sandbox_cleanup_session_in(&cfg, "sess-42", remove_worktree = true)
	testing.expect_value(t, removed, 2)
	testing.expect_value(t, len(cfg.instances), 1)
	testing.expect_value(t, cfg.instances[0].sandbox_id, "diri-sb-other999")
	testing.expect(t, !os.exists(wt_dir), "backing worktree removed on cleanup")
	testing.expect(t, os.exists(outside_dir), "main checkout untouched")

	// Verify exact shim calls were logged (direct-exec, no shell wrapper).
	raw, err := os.read_entire_file_from_path(log_path, context.temp_allocator)
	testing.expect(t, err == nil)
	calls := string(raw)
	testing.expect(t, strings.contains(calls, "clone macos-sequoia-base diri-sb-99887766"))
	testing.expect(t, strings.contains(calls, "set diri-sb-99887766 --cpu 4 --memory 8192"))
	testing.expect(t, strings.contains(calls, "stop diri-sb-11112222"))
	testing.expect(t, strings.contains(calls, "rm --force diri-sb-11112222"))
	testing.expect(t, strings.contains(calls, "stop diri-sb-99887766"))
	testing.expect(t, strings.contains(calls, "delete diri-sb-99887766"))
}

@(test)
test_sandbox_checkout_picker_transitions :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	saved_rem := g_remote
	saved_plat := g_sandbox_platform_override
	sandbox_reset_global()
	defer {
		sandbox_reset_global()
		g_remote = saved_rem
		g_sandbox_platform_override = saved_plat
	}
	g_remote = {}
	g_sandbox.no_persist = true
	g_sandbox_platform_override = 1
	sandbox_ensure_loaded()

	// All localized strings must be non-empty across EN, ES, ZH.
	for loc in Locale {
		for s in Sandbox_Str {
			testing.expect(t, len(sbtr(loc, s)) > 0)
		}
	}

	// Settings nav includes Sandboxes cleanly.
	seen: [len(Settings_Tab)]bool
	here := 0
	for tab in Settings_Tab {
		if !settings_tab_here(tab) do continue // a page this system has no use for
		seen[settings_nav_pos(tab)] = true
		here += 1
	}
	for s in seen[:here] do testing.expect(t, s)
	testing.expect_value(t, settings_nav_pos(.Sandboxes), settings_nav_pos(.Hosts) + 1)

	app := new(App_State)
	defer free(app)
	defer delete(app.checkout.branches)
	app.group_count = 1
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], "/repo")
	app.checkout.is_git_repo = true
	append(&app.checkout.branches, "main", "feat/auth")
	app.checkout.current_branch_len = copy(app.checkout.current_branch_buf[:], "main")
	app.checkout.default_branch_len = copy(app.checkout.default_branch_buf[:], "main")
	saved_menu := g_ckm.menu
	defer g_ckm.menu = saved_menu
	defer delete(g_remote.hosts)
	defer delete(g_remote.conns)

	count :: proc(app: ^App_State, menu: Ckm_Menu, kind: Ckm_Kind) -> (n: int) {
		g_ckm.menu = menu
		L := ckm_layout(app)
		for i in 0 ..< L.count do if ckm_row(&L, i).kind == kind do n += 1
		return
	}

	// No runtime, no host: no machine pill. A host shows it, still without sandboxes.
	testing.expect(t, !ckm_has_machines(app))
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, nil)
	testing.expect(t, ckm_has_machines(app))
	testing.expect_value(t, count(app, .Machine, .Sandbox), 0)

	// Apple Container installed: its two profiles, not the Tart one.
	g_sandbox.statuses[.Apple_Container].installed = true
	testing.expect_value(t, count(app, .Machine, .Sandbox), 2)
	pick :: proc(app: ^App_State, kind: Ckm_Kind, idx: int) {
		g_ckm.menu = .Machine
		L := ckm_layout(app)
		for i in 0 ..< L.count do if r := ckm_row(&L, i); r.kind == kind && r.idx == idx {
			ckm_execute(app, &L, i)
			break
		}
	}
	g_remote.machine = 1
	pick(app, .Sandbox, 1)
	testing.expect_value(t, g_remote.machine, 0)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.Sandbox)
	testing.expect_value(t, g_sandbox.cfg.selected_profile, "default-node")
	testing.expect_value(t, remote_machine_label(app), "Sandbox · Node 22")
	L := ckm_layout(app)
	testing.expect_value(t, ckm_row(&L, ckm_initial_index(app, &L)), ckm_row(&L, 3)) // this Mac, forge, Ubuntu, Node

	// The branch menu then lists only what the sandbox's worktree starts from, and picking keeps the sandbox.
	g_ckm.menu = .Branch
	L = ckm_layout(app)
	testing.expect_value(t, L.count, 2)
	testing.expect_value(t, L.fixed, 0)
	ckm_execute(app, &L, 1)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.Sandbox)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "feat/auth")
	pbuf: [96]u8
	testing.expect_value(t, checkout_pill_label(&app.checkout, .EN, pbuf[:]), "New worktree from feat/auth")
	// Another project's remembered branch never takes the session out of the sandbox.
	_ = checkout_apply_remembered(&app.checkout)
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.Sandbox)

	// No folder: nothing to put in a sandbox, so the pill does not claim one.
	app.new_chat_group = -1
	testing.expect(t, !ckm_sandboxed(app))
	app.new_chat_group = 0

	// A host, or this Mac again, leaves the sandbox.
	pick(app, .Machine, 1)
	testing.expect(t, app.checkout.mode != .Sandbox)
	pick(app, .Sandbox, 0)
	pick(app, .Machine, 0)
	testing.expect(t, app.checkout.mode != .Sandbox)
	testing.expect_value(t, remote_machine_label(app), "This Mac")
}

// 2x Retina headless Metal visual verification for Local Sandboxes.
// Run with `-define:SANDBOX_PNG_OUT=/tmp/sandbox-shots` to capture 5 screenshots:
//   01-composer-sandbox-machine-dark.png, 05-composer-sandbox-branch-dark.png
//   02-settings-sandboxes-dark.png
//   03-settings-sandboxes-uninstalled-dark.png
//   04-settings-sandboxes-light.png
@(test)
test_sandbox_ui_screenshots :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_home := test_home_save()
	defer test_home_restore(saved_home)

	home_raw := fmt.tprintf("%s/../build/test-homes/sb-ui-%d", #directory, os.get_pid())
	home, _ := filepath.clean(home_raw, context.allocator)
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	repo_dir := fmt.aprintf("%s/dirijor", home)
	_ = os.make_directory_all(repo_dir)
	defer { wl_remove_tree(home); delete(home); delete(repo_dir) }
	_ = os.set_env("HOME", home)

	// Initialize a minimal local git repo so the real checkout pill & branch list populate.
	_, _, _ = wtc_git("git", repo_dir, "init", "-b", "main")
	_, _, _ = wtc_git("git", repo_dir, "config", "user.email", "dev@example.com")
	_, _, _ = wtc_git("git", repo_dir, "config", "user.name", "Dev")
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", repo_dir), transmute([]u8)string("# dirijor\n"))
	_, _, _ = wtc_git("git", repo_dir, "add", "README.md")
	_, _, _ = wtc_git("git", repo_dir, "commit", "-m", "init")
	_, _, _ = wtc_git("git", repo_dir, "branch", "feat/local-sandboxes")

	has_png := len(SANDBOX_PNG_OUT) > 0
	if has_png do _ = os.make_directory_all(SANDBOX_PNG_OUT)

	diri_os_wake_owner_only(true)
	saved_rem := g_remote
	saved_plat := g_sandbox_platform_override
	saved_sb_ui := g_sandbox_ui
	sandbox_reset_global()
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.dark_mode = true
		g_app.checkout = {}
		g_app.group_count = 0
		g_app.new_chat_group = -1
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		delete(g_remote.records)
		g_remote = saved_rem
		sandbox_reset_global()
		g_sandbox_ui = saved_sb_ui
		g_sandbox_platform_override = saved_plat
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F, n := 16) { for _ in 0 ..< n do _ = frame(f) }
	click :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(f, 6)
	}
	shot :: proc(f: ^F, has_png: bool, name: string) {
		if !has_png do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", SANDBOX_PNG_OUT, name), f.qc, f.w, f.h, &bg[0])
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_app.active_agent = -1
	g_app.group_count = 1
	g_app.new_chat_group = 0
	g_app.groups[0] = Sidebar_Group{}
	g_app.groups[0].name_len = copy(g_app.groups[0].name_buf[:], "dirijor")
	g_app.groups[0].path_len = copy(g_app.groups[0].path_buf[:], repo_dir)

	g_remote = {booted = true, no_persist = true}
	g_sandbox_platform_override = 1
	g_sandbox.no_persist = true
	sandbox_ensure_loaded()
	h := runtime.heap_allocator()

	// Seed installed Apple Container + Tart runtimes + Tart images + one offline profile + one active sandbox.
	g_sandbox.statuses[.Apple_Container] = Sandbox_Runtime_Status{
		runtime   = .Apple_Container,
		installed = true,
		bin_path  = strings.clone("/usr/local/bin/container", h),
		version   = strings.clone("0.4.1", h),
		probed    = true,
	}
	g_sandbox.statuses[.Tart_VM] = Sandbox_Runtime_Status{
		runtime   = .Tart_VM,
		installed = true,
		bin_path  = strings.clone("/opt/homebrew/bin/tart", h),
		version   = strings.clone("2.24.0", h),
		probed    = true,
	}
	append(&g_sandbox.tart_images,
		Sandbox_Tart_Image{source = strings.clone("local", h), name = strings.clone("macos-sequoia-base", h), size = strings.clone("50G", h), state = strings.clone("stopped", h)},
		Sandbox_Tart_Image{source = strings.clone("oci", h), name = strings.clone("ubuntu-24.04", h), size = strings.clone("12G", h), state = strings.clone("stopped", h)},
	)
	if p1 := sandbox_find_profile(&g_sandbox.cfg, "default-node"); p1 != nil {
		p1.allow_network = false
	}
	_ = sandbox_register_instance(&g_sandbox.cfg, Sandbox_Instance{
		sandbox_id   = "diri-sb-4a8c1f02",
		session_id   = "term-demo-1",
		profile_id   = "default-container",
		profile_name = "Ubuntu 24.04",
		runtime      = .Apple_Container,
		image        = "ubuntu:24.04",
		branch       = "feat/local-sandboxes",
		running      = true,
	})

	// Sync checkout state from the real temporary git repo and select Sandbox mode.
	checkout_sync_for_path(&g_app.checkout, repo_dir, true)
	checkout_select_sandbox(&g_app.checkout)
	settle(&f)

	// Screenshot 1: Composer in a sandbox: the machine menu with its profiles, then the branches it can start from (dark).
	lg := pt_launchpad(f.w, f.h)
	testing.expect(t, lg.machine_pill_r.w > 0 && lg.checkout_pill_r.w > 0)
	ckm_open(&g_app, .Machine, lg.machine_pill_r, f.w, f.h)
	settle(&f)
	shot(&f, has_png, "01-composer-sandbox-machine-dark")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	ckm_open(&g_app, .Branch, lg.checkout_pill_r, f.w, f.h)
	settle(&f)
	shot(&f, has_png, "05-composer-sandbox-branch-dark")
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)

	// Screenshot 2: Settings › Sandboxes (both runtimes installed, profiles, active sandbox row, dark).
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Sandboxes
	settle(&f)
	testing.expect(t, g_sandbox_ui.prof_count == 3)
	testing.expect(t, g_sandbox_ui.inst_count == 1)
	shot(&f, has_png, "02-settings-sandboxes-dark")

	// Interactive check: toggle Network/Offline on profile 0, open Add form, dismiss with Escape.
	click(&f, g_sandbox_ui.prof_net_r[0].x + 10, g_sandbox_ui.prof_net_r[0].y + 10)
	testing.expect(t, !g_sandbox.cfg.profiles[0].allow_network)
	click(&f, g_sandbox_ui.prof_net_r[0].x + 10, g_sandbox_ui.prof_net_r[0].y + 10)
	testing.expect(t, g_sandbox.cfg.profiles[0].allow_network)

	click(&f, g_sandbox_ui.add_btn_r.x + 10, g_sandbox_ui.add_btn_r.y + 10)
	testing.expect(t, g_sandbox_ui.form_open)
	testing.expect(t, sandbox_settings_escape(&g_app))
	testing.expect(t, !g_sandbox_ui.form_open)

	// Screenshot 4 (before mutating uninstalled state): Settings › Sandboxes in light theme.
	g_app.dark_mode = false
	settle(&f)
	shot(&f, has_png, "04-settings-sandboxes-light")

	// Screenshot 3: Settings › Sandboxes when Tart is not installed (clean install hint, dark).
	g_app.dark_mode = true
	sandbox_status_destroy(&g_sandbox.statuses[.Tart_VM], h)
	g_sandbox.statuses[.Tart_VM] = Sandbox_Runtime_Status{runtime = .Tart_VM, installed = false, probed = true}
	sandbox_tart_images_destroy(&g_sandbox.tart_images, h)
	// Also clear active sandboxes to verify Active sandboxes section disappears when count == 0.
	for &inst in g_sandbox.cfg.instances do sandbox_instance_destroy(&inst, h)
	clear(&g_sandbox.cfg.instances)
	settle(&f)
	testing.expect(t, g_sandbox_ui.inst_count == 0)
	testing.expect(t, g_sandbox_ui.copy_cmd_r[.Tart_VM].w > 0)
	shot(&f, has_png, "03-settings-sandboxes-uninstalled-dark")
}

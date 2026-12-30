package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// phone_new_project.odin: which addresses are taken, and clones over a pretend ssh that serves a bare
// repository from a scratch folder. Nothing here reaches a network.

@(test)
test_clone_addresses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	good := [?][3]string{ // typed, given to git, folder
		{"cristi/diri", "https://github.com/cristi/diri.git", "diri"},
		{" cristi/diri.git ", "https://github.com/cristi/diri.git", "diri"},
		{"github.com/cristi/diri", "https://github.com/cristi/diri.git", "diri"},
		{"https://github.com/cristi/diri/tree/main/src?tab=readme#top", "https://github.com/cristi/diri.git", "diri"},
		{"https://www.github.com/cristi/diri/", "https://github.com/cristi/diri.git", "diri"},
		{"https://gitlab.com/group/sub/site.git", "https://gitlab.com/group/sub/site.git", "site"},
		{"HTTPS://git.example.com:8443/a/b", "https://git.example.com:8443/a/b", "b"},
		{"https://ghp_0123456789@example.com/a/b.git", "https://example.com/a/b.git", "b"},
		{"https://org@dev.azure.com/org/My%20App/_git/web", "https://dev.azure.com/org/My%20App/_git/web", "web"},
		{"git@github.com:cristi/diri.git", "git@github.com:cristi/diri.git", "diri"},
		{"work:repos/site", "work:repos/site", "site"},
		{"ssh://git@example.com:2222/~me/site.git", "ssh://git@example.com:2222/~me/site.git", "site"},
	}
	for g in good {
		s, err := clone_source(g[0])
		testing.expectf(t, err == "", "%q is taken: %s", g[0], err)
		testing.expect_value(t, s.url, g[1])
		testing.expect_value(t, s.name, g[2])
	}
	s, _ := clone_source("cristi/diri")
	testing.expect_value(t, s.other, "git@github.com:cristi/diri.git")
	s, _ = clone_source("https://github.com/cristi/diri")
	testing.expect_value(t, s.other, "")

	for bad in ([?]string{
		"", "diri", "-u/x", "--upload-pack=touch /tmp/x", "a/b/c", "/etc/passwd", "../x", "./x", "~/code/x", "a/..", "a/-b", "owner/na me",
		"ext::sh -c touch% /tmp/x", "EXT::x", "fd::3", "file:///etc", "file:/etc", "FILE:x/y", "http://example.com/a/b", "git://example.com/a", "ftp://example.com/a",
		"https://", "https://example.com", "https://example.com/", "https://-x.com/a", "https://example.com:0/a", "https://example.com:99999/a", "https://example.com:22;id/a",
		"https://example.com/-x", "https://example.com/a/../b", "https://example.com/a?x=$(id)", "https://exa mple.com/a", "https://example.com/a\nb",
		"ssh://-oProxyCommand=id/x", "ssh://-oProxyCommand=id@example.com/x", "ssh://git:pw@example.com/x", "-oProxyCommand=id:x/y", "git@-oProxyCommand=id:x", "git@example.com:-x", "git@example.com:a/../../b", "git@example.com:a;id",
		"C:\\code\\x", "github.com/cristi", "https://github.com/cristi",
	}) {
		_, err := clone_source(bad)
		testing.expectf(t, len(err) > 0, "%q is refused", bad)
	}
	_, err := clone_source("https://me:s3cret@example.com/a/b.git")
	testing.expect(t, strings.contains(err, "password") && !strings.contains(err, "s3cret"))
}

@(test)
test_clone_words_never_repeat_git :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for said in ([?]string{
		"fatal: unable to access 'https://tok3n@h.test/a/': Could not resolve host: h.test",
		"fatal: Authentication failed for 'https://tok3n@h.test/a/'",
		"remote: tok3n\nfatal: something new",
		"git@h.test: Permission denied (publickey). tok3n",
		"Host key verification failed. tok3n",
	}) {
		w := clone_error_words(said, "h.test")
		testing.expect(t, len(w) > 0 && !strings.contains(w, "tok3n") && !strings.contains(w, "fatal"))
	}
	step, pct, ok := clone_progress("Cloning into 'x'...\nremote: Counting objects: 100% (9/9)\rReceiving objects:   7% (1/9)\rReceiving objects:  42% (4/9), 3.1 MiB")
	testing.expect(t, ok && step == .Downloading && pct == 42)
	step, pct, ok = clone_progress("Receiving objects: 100% (9/9), done.\nResolving deltas:  50% (1/2)\rResolving del")
	testing.expect(t, ok && step == .Unpacking && pct == 50)
	step, pct, ok = clone_progress("Receiving objects:")
	testing.expect(t, !ok)
	for n in ([?]string{"site", "My app", "décor", "a.b"}) do testing.expect(t, new_project_name_ok(n))
	for n in ([?]string{"", ".", "..", ".git", "-x", "a/b", "a\\b", "a:b", " a", "a ", "a.", "a\n", "\xff"}) do testing.expectf(t, !new_project_name_ok(n), "%q", n)
}

when ODIN_OS != .Windows {

@(private = "file")
call :: proc(t: ^testing.T, method, path: string, body := "", want := 200, loc := #caller_location) -> json.Object {
	res := phone_test_dispatch(method, path, body)
	testing.expect_value(t, res.status, want, loc)
	v, _ := json.parse(res.body[:], allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

// The job once it stops running.
@(private = "file")
settled :: proc(t: ^testing.T, id: string, loc := #caller_location) -> json.Object {
	for _ in 0 ..< 1000 {
		jobs, _ := call(t, "GET", "/api/projects/new")["jobs"].(json.Array)
		for j in jobs {
			o := j.(json.Object)
			if json_obj_str(o, "id", "") == id && json_obj_str(o, "state", "") != "running" do return o
		}
		diri_sleep_ms(20)
	}
	testing.fail_now(t, "the clone ends", loc)
}

@(private = "file")
sh :: proc(t: ^testing.T, dir, script: string, loc := #caller_location) {
	st, _, e, err := proc_exec(os.Process_Desc{command = {"/bin/sh", "-ec", script}, working_dir = dir}, context.temp_allocator)
	testing.expectf(t, err == nil && st.exit_code == 0, "%s", string(e), loc = loc)
}

@(private = "file")
set :: proc(key, value: string) -> (old: string, had: bool) {
	old, had = os.lookup_env(key, context.allocator)
	os.set_env(key, value)
	return
}

@(private = "file")
put_back :: proc(key, old: string, had: bool) {
	if had do os.set_env(key, old)
	else do os.unset_env(key)
	delete(old)
}

@(test)
test_phone_new_project_and_clone :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	defer free_all(context.temp_allocator)
	dir := fmt.aprintf("%s/diri-newproj-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	defer delete(dir)
	os.remove_all(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	g_phone_data_dir = dir
	defer g_phone_data_dir = ""
	defer phone_new_reset()

	// A repository, one that names a submodule, and an ssh that serves it or says no.
	sh(t, dir, `mkdir code; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q -b main src; cd src; echo hi > a.txt
printf '[submodule "s"]\n\tpath = s\n\turl = ext::touch pwned\n' > .gitmodules
git add .; git -c user.name=t -c user.email=t@t commit -qm one; cd ..; git clone -q --bare src repo.git
cat > ssh <<'S'
#!/bin/sh
echo "$@" >> "$(dirname "$0")/ssh.log"
case "$*" in
  *slow.test*) echo "Receiving objects:  12% (1/9)" >&2; sleep 60;;
  *no.test*) echo "git@no.test: Permission denied (publickey)." >&2; exit 255;;
esac
exec git-upload-pack "$(dirname "$0")/repo.git"
S
chmod +x ssh; mkdir -p code/taken; echo mine > code/taken/keep`)
	o1, h1 := set("GIT_SSH_COMMAND", fmt.tprintf("%s/ssh", dir))
	defer put_back("GIT_SSH_COMMAND", o1, h1)
	o2, h2 := set("GIT_CONFIG_GLOBAL", "/dev/null")
	defer put_back("GIT_CONFIG_GLOBAL", o2, h2)
	st, ep, _, _ := proc_exec(os.Process_Desc{command = {"git", "--exec-path"}}, context.temp_allocator)
	_ = st
	o3, h3 := set("PATH", fmt.tprintf("%s:%s", os.get_env("PATH", context.temp_allocator), strings.trim_space(string(ep))))
	defer put_back("PATH", o3, h3)

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("code"), path = fmt.aprintf("%s/code", dir)})
	pump := test_pump_start(&d)
	defer test_pump_stop(pump)
	body :: proc(dir, id, kind, name, url: string) -> string {
		return fmt.tprintf(`{{"id":"%s","kind":"%s","parent":"%s/code","name":"%s","url":"%s"}}`, id, kind, dir, name, url)
	}

	// An empty one: git, and a project of its own though its parent is one too.
	_ = call(t, "POST", "/api/projects/new", body(dir, "n-1", "empty", "fresh", ""))
	o := settled(t, "n-1")
	fresh := fmt.tprintf("%s/code/fresh", dir)
	testing.expect_value(t, json_obj_str(o, "state", ""), "done")
	testing.expect_value(t, json_obj_str(o, "projectID", ""), fresh)
	testing.expect(t, os.is_dir(fmt.tprintf("%s/.git", fresh)))
	testing.expect_value(t, len(d.state.groups), 2)

	// A clone. The same request again is the same clone.
	for _ in 0 ..< 2 do _ = call(t, "POST", "/api/projects/new", body(dir, "c-1", "clone", "", "git@ok.test:me/site.git"))
	o = settled(t, "c-1")
	testing.expect_value(t, json_obj_str(o, "state", ""), "done")
	testing.expect_value(t, json_obj_str(o, "name", ""), "site")
	testing.expect(t, os.is_file(fmt.tprintf("%s/code/site/a.txt", dir)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/site/pwned", dir)))
	testing.expect_value(t, len(d.state.groups), 3)
	log, _ := os.read_entire_file_from_path(fmt.tprintf("%s/ssh.log", dir), context.temp_allocator)
	testing.expect(t, strings.contains(string(log), "BatchMode=yes"))
	testing.expect_value(t, strings.count(string(log), "ok.test"), 1)

	// A folder that is there stays as it is.
	o = call(t, "POST", "/api/projects/new", body(dir, "c-2", "clone", "taken", "git@ok.test:me/site.git"), 409)
	testing.expect(t, strings.contains(json_obj_str(o, "error", ""), "already"))
	testing.expect(t, os.is_file(fmt.tprintf("%s/code/taken/keep", dir)))
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-3", "clone", "../out", "git@ok.test:me/site.git"), 400)
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-3", "clone", "x", "ext::sh"), 400)
	_ = call(t, "POST", "/api/projects/new", `{"id":"c-3","kind":"empty","name":"x","parent":"/nowhere/at/all"}`, 404)

	// Refused by the server: said in our words, and the folder is gone.
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-4", "clone", "no", "git@no.test:me/no.git"))
	o = settled(t, "c-4")
	testing.expect_value(t, json_obj_str(o, "state", ""), "failed")
	testing.expect_value(t, json_obj_str(o, "error", ""), "no.test didn't accept your Mac's SSH key.")
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/no", dir)))

	// Cancelled while it runs, and a third one waits its turn.
	slow := fmt.tprintf("%s/code/slow", dir)
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-5", "clone", "slow", "git@slow.test:me/slow.git"))
	testing.expect(t, os.is_dir(slow))
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-6", "clone", "slow2", "git@slow.test:me/slow.git"))
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-7", "clone", "slow3", "git@slow.test:me/slow.git"), 409)
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/slow3", dir)))
	for id in ([?]string{"c-5", "c-6"}) {
		_ = call(t, "POST", fmt.tprintf("/api/projects/new/%s/cancel", id))
		testing.expect_value(t, json_obj_str(settled(t, id), "state", ""), "cancelled")
	}
	testing.expect(t, !os.exists(slow))
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/slow2", dir)))
	_ = call(t, "POST", "/api/projects/new/zz/cancel", "", 404)
	testing.expect_value(t, len(d.state.groups), 3)

	// A daemon that stops ends its clones and says why.
	_ = call(t, "POST", "/api/projects/new", body(dir, "c-8", "clone", "cut", "git@slow.test:me/slow.git"))
	_ = phone_new_halt()
	o = settled(t, "c-8")
	testing.expect_value(t, json_obj_str(o, "state", ""), "failed")
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/cut", dir)))

	// One that died left a record: the next start removes that folder, and only if it is the same one.
	phone_new_reset()
	sh(t, dir, "mkdir -p code/half code/other phone-new; echo x > code/half/part; echo mine > code/other/keep")
	fi, _ := os.lstat(fmt.tprintf("%s/code/half", dir), context.temp_allocator)
	for c in ([?][2]string{{"half", fmt.tprintf("%d", fi.inode)}, {"other", fmt.tprintf("%d", fi.inode)}}) {
		_ = os.write_entire_file(fmt.tprintf("%s/phone-new/l-%s.json", dir, c[0]), transmute([]u8)fmt.tprintf(`{{"path":"%s/code/%s","name":"%s","clone":true,"inode":"%s"}}`, dir, c[0], c[0], c[1]))
	}
	phone_new_boot(dir)
	testing.expect_value(t, json_obj_str(settled(t, "l-half"), "state", ""), "failed")
	for _ in 0 ..< 200 {
		ents, _ := os.read_all_directory_by_path(fmt.tprintf("%s/phone-new", dir), context.temp_allocator)
		if len(ents) == 0 do break
		diri_sleep_ms(10)
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/code/half", dir)))
	testing.expect(t, os.is_file(fmt.tprintf("%s/code/other/keep", dir)))
}

}

package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import mv "../move"

@(private = "file")
bkt_mktemp :: proc(tag: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.tprintf("%s/diri-bk-test-%s-%d-%d", tmp, tag, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	backup_mkdirs_0700(dir)
	return dir
}

@(private = "file")
bkt_write :: proc(path, body: string) {
	ok := backup_write_file_private(path, transmute([]u8)body)
	assert(ok)
}

@(private = "file")
bkt_read :: proc(path: string) -> string {
	b, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return ""
	return string(b)
}

@(private = "file")
bkt_git :: proc(dir: string, args: ..string) -> bool {
	cmd := make([dynamic]string, 0, len(args) + 3, context.temp_allocator)
	append(&cmd, "git", "-C", dir)
	append(&cmd, ..args)
	st, _, _, err := proc_exec({command = cmd[:]}, context.temp_allocator)
	return err == nil && st.exited && st.exit_code == 0
}

@(test)
test_backup_relocate_path_boundaries :: proc(t: ^testing.T) {
	p, ch := backup_relocate_path("/Users/al", "/Users/al", "/Users/alice")
	testing.expect(t, ch)
	testing.expect_value(t, p, "/Users/alice")

	p, ch = backup_relocate_path("/Users/al/code/app", "/Users/al", "/Users/alice")
	testing.expect(t, ch)
	testing.expect_value(t, p, "/Users/alice/code/app")

	// Prefix collision must NOT match
	p, ch = backup_relocate_path("/Users/alex/code/app", "/Users/al", "/Users/alice")
	testing.expect(t, !ch)
	testing.expect_value(t, p, "/Users/alex/code/app")

	// Reverse shrink rename
	p, ch = backup_relocate_path("/Users/alice/fun/diri", "/Users/alice", "/Users/al")
	testing.expect(t, ch)
	testing.expect_value(t, p, "/Users/al/fun/diri")

	// file:// URI
	p, ch = backup_relocate_path("file:///Users/alice/docs", "/Users/alice", "/home/bob")
	testing.expect(t, ch)
	testing.expect_value(t, p, "file:///home/bob/docs")

	// macOS realpath (/private/...) from proc_pidinfo / git
	p, ch = backup_relocate_path("/private/var/folders/old/repo", "/var/folders/old", "/Users/bob")
	testing.expect(t, ch)
	testing.expect_value(t, p, "/Users/bob/repo")

	// Identical home is a no-op
	p, ch = backup_relocate_path("/Users/alice/docs", "/Users/alice", "/Users/alice")
	testing.expect(t, !ch)
	testing.expect_value(t, p, "/Users/alice/docs")
}

@(test)
test_backup_relocate_claude_dir :: proc(t: ^testing.T) {
	// Username containing a dash: sample_cwd yields exact mapping
	got := backup_relocate_claude_dir("-Users-john-doe-my-app", "/Users/john-doe/my-app", "/Users/john-doe", "/Users/jane")
	testing.expect_value(t, got, "-Users-jane-my-app")

	// Fallback prefix replacement respects '-' boundary
	got = backup_relocate_claude_dir("-Users-al-code-proj", "", "/Users/al", "/Users/bob")
	testing.expect_value(t, got, "-Users-bob-code-proj")

	got = backup_relocate_claude_dir("-Users-alex-code-proj", "", "/Users/al", "/Users/bob")
	testing.expect_value(t, got, "-Users-alex-code-proj")
}

@(test)
test_backup_json_rewrite_preserves_prose_and_remote :: proc(t: ^testing.T) {
	// 1. state.json: rewrites group path, cwd, attachments, approval project; keeps remote_cwd and prose
	st_in := `{"version":1,"groups":[{"name":"app","path":"/Users/alice/app"}],"threads":[{"id":"t-1","cwd":"/Users/alice/app","remote_cwd":"/Users/alice/remote-copy","messages":[{"from_user":true,"text":"Check /Users/alice/app/README.md please","attachments":["/Users/alice/.diri-odin/pasted-images/a.png"]}]}],"approval_rules":[{"project":"/Users/alice/app","tool":"Bash"}]}`
	st_out := string(backup_rewrite_json_bytes(transmute([]u8)st_in, "/Users/alice", "/Users/bob", .General))
	testing.expect(t, strings.contains(st_out, `"/Users/bob/app"`), "group/thread cwd relocated")
	testing.expect(t, strings.contains(st_out, `"/Users/bob/.diri-odin/pasted-images/a.png"`), "attachment relocated")
	testing.expect(t, strings.contains(st_out, `"remote_cwd":"/Users/alice/remote-copy"`), "remote_cwd preserved")
	testing.expect(t, strings.contains(st_out, `"text":"Check /Users/alice/app/README.md please"`), "chat prose preserved")

	// 2. terms/index.json: rewrites cwd, launch_cwd, double-encoded meta.project, and resets boot=1
	ti_in := `{"version":1,"boot":999999,"terms":[{"id":"dt1","agent":"Claude","cwd":"/Users/alice/app","launch_cwd":"/Users/alice/app","meta":"{\"project\":\"/Users/alice/app\",\"ts\":42}"}]}`
	ti_out := string(backup_rewrite_json_bytes(transmute([]u8)ti_in, "/Users/alice", "/Users/bob", .Terms_Index))
	testing.expect(t, strings.contains(ti_out, `"boot":1`), "boot reset to 1")
	testing.expect(t, strings.contains(ti_out, `"cwd":"/Users/bob/app"`), "term cwd relocated")
	testing.expect(t, strings.contains(ti_out, `\"project\":\"/Users/bob/app\"`), "double-encoded meta.project relocated")

	// 3. remote-sessions.json: rewrites local project, preserves remote host cwd
	rs_in := `{"version":1,"sessions":[{"sid":"s1","host":"box","cwd":"/Users/alice/on-box","project":"/Users/alice/local-proj"}]}`
	rs_out := string(backup_rewrite_json_bytes(transmute([]u8)rs_in, "/Users/alice", "/Users/bob", .Remote_Sessions))
	testing.expect(t, strings.contains(rs_out, `"cwd":"/Users/alice/on-box"`), "remote cwd preserved")
	testing.expect(t, strings.contains(rs_out, `"project":"/Users/bob/local-proj"`), "local project relocated")

	// 4. project-style.json: rewrites object keys
	ps_in := `{"version":1,"projects":{"/Users/alice/app":{"icon":"star"}}}`
	ps_out := string(backup_rewrite_json_bytes(transmute([]u8)ps_in, "/Users/alice", "/Users/bob", .General))
	testing.expect(t, strings.contains(ps_out, `"/Users/bob/app":{"icon":"star"}`), "object key relocated")

	// 5. journal/threads.jsonl: rewrites g, cwd, atts; preserves rcwd & text
	jl_in := `{"r":"u","th":"t-1","g":"/Users/alice/app","cwd":"/Users/alice/app","rcwd":"/Users/alice/box","atts":["/Users/alice/.diri-odin/pasted-images/p.png"],"text":"Keep /Users/alice/app verbatim"}` + "\n"
	jl_out := string(backup_rewrite_jsonl_bytes(transmute([]u8)jl_in, "/Users/alice", "/Users/bob", .General))
	testing.expect(t, strings.contains(jl_out, `"g":"/Users/bob/app"`), "journal group_path relocated")
	testing.expect(t, strings.contains(jl_out, `"cwd":"/Users/bob/app"`), "journal cwd relocated")
	testing.expect(t, strings.contains(jl_out, `"/Users/bob/.diri-odin/pasted-images/p.png"`), "journal atts relocated")
	testing.expect(t, strings.contains(jl_out, `"rcwd":"/Users/alice/box"`), "journal rcwd preserved")
	testing.expect(t, strings.contains(jl_out, `"text":"Keep /Users/alice/app verbatim"`), "journal text preserved")
}

@(test)
test_backup_full_roundtrip_renamed_home :: proc(t: ^testing.T) {
	root := bkt_mktemp("roundtrip")
	defer _ = os.remove_all(root)

	old_home := fmt.tprintf("%s/old-alice", root)
	new_home := fmt.tprintf("%s/new-bob-smith", root)
	old_data := fmt.tprintf("%s/.diri-odin", old_home)
	old_phone := fmt.tprintf("%s/phone-src", root)
	new_phone := fmt.tprintf("%s/phone-dst", root)
	archive := fmt.tprintf("%s/backup.diri-backup", root)

	old_proj := fmt.tprintf("%s/code/my-app", old_home)
	new_proj := fmt.tprintf("%s/code/my-app", new_home)

	claude_sid := "11111111-2222-3333-4444-555555555555"
	codex_sid  := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	gemini_sid := "gem-conv-9999"

	// Populate old ~/.diri-odin
	bkt_write(fmt.tprintf("%s/state.json", old_data), fmt.tprintf(
		`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true}},"groups":[{{"name":"my-app","path":"%s"}}],"threads":[{{"id":"t-1","group_idx":0,"title":"Auth fix","cwd":"%s","claude_sid":"%s","codex_sid":"%s","remote_cwd":"/srv/my-app","messages":[{{"from_user":true,"text":"Look at %s","attachments":["%s/.diri-odin/pasted-images/img1.png"]}}]}}]}}`,
		old_proj, old_proj, claude_sid, codex_sid, old_proj, old_home,
	))
	bkt_write(fmt.tprintf("%s/journal/threads.jsonl", old_data), fmt.tprintf(
		"{{\"r\":\"u\",\"th\":\"t-closed\",\"g\":\"%s\",\"cwd\":\"%s\",\"text\":\"Closed gemini thread\"}}\n{{\"r\":\"s\",\"th\":\"t-closed\",\"p\":\"gemini\",\"sid\":\"%s\"}}\n",
		old_proj, old_proj, gemini_sid,
	))
	bkt_write(fmt.tprintf("%s/journal/schedules.jsonl", old_data), fmt.tprintf(
		"{{\"id\":\"sc-1\",\"name\":\"Daily\",\"cwd\":\"%s\"}}\n", old_proj,
	))
	bkt_write(fmt.tprintf("%s/terms/index.json", old_data), fmt.tprintf(
		`{{"version":1,"boot":12345678,"terms":[{{"id":"dt1","agent":"Claude","cwd":"%s","launch_cwd":"%s","resume":"%s","meta":"{{\"project\":\"%s\",\"ts\":100}}","closed":false,"ended":false}}]}}`,
		old_proj, old_proj, claude_sid, old_proj,
	))
	bkt_write(fmt.tprintf("%s/terms/dt1.snap", old_data), "SNAP-BYTES-XYZ")
	bkt_write(fmt.tprintf("%s/layout.json", old_data), fmt.tprintf(`{{"version":1,"active":{{"home":"%s"}}}}`, old_proj))
	bkt_write(fmt.tprintf("%s/project-style.json", old_data), fmt.tprintf(`{{"version":1,"projects":{{"%s":{{"icon":"rocket"}}}}}}`, old_proj))
	bkt_write(fmt.tprintf("%s/spaces.json", old_data), fmt.tprintf(`{{"version":1,"spaces":[{{"id":"a","name":"Work","projects":["%s"]}}]}}`, old_proj))
	bkt_write(fmt.tprintf("%s/collapsed.json", old_data), fmt.tprintf(`{{"version":1,"collapsed":["%s"]}}`, old_proj))
	bkt_write(fmt.tprintf("%s/remote-sessions.json", old_data), fmt.tprintf(`{{"version":1,"sessions":[{{"sid":"rs1","host":"forge","cwd":"%s/remote","project":"%s"}}]}}`, old_home, old_proj))
	bkt_write(fmt.tprintf("%s/notes/n1.json", old_data), fmt.tprintf(`{{"id":"n1","title":"Plan","project_path":"%s"}}`, old_proj))
	bkt_write(fmt.tprintf("%s/pasted-images/img1.png", old_data), "PNGDATA")
	// Runtime/cache files that MUST be skipped
	bkt_write(fmt.tprintf("%s/daemon.sock", old_data), "SOCKET")
	bkt_write(fmt.tprintf("%s/search.sqlite", old_data), "SQLITE")
	bkt_write(fmt.tprintf("%s/crashes/c1.crash", old_data), "CRASH")

	// Claude transcript + subagent under old home
	old_cl_dir := mv.claude_project_dir(old_proj)
	bkt_write(fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", old_home, old_cl_dir, claude_sid),
		fmt.tprintf("{{\"type\":\"user\",\"cwd\":\"%s\",\"message\":\"hello\"}}\n", old_proj))
	bkt_write(fmt.tprintf("%s/.claude/projects/%s/%s/subagents/sub1.jsonl", old_home, old_cl_dir, claude_sid),
		fmt.tprintf("{{\"type\":\"assistant\",\"cwd\":\"%s\"}}\n", old_proj))

	// Codex transcript under old home
	bkt_write(fmt.tprintf("%s/.codex/sessions/2026/12/17/rollout-2026-12-17T00-00-00-%s.jsonl", old_home, codex_sid),
		fmt.tprintf("{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":\"%s\"}}}}\n", old_proj))

	// Gemini transcript + history under old home
	bkt_write(fmt.tprintf("%s/.gemini/antigravity-cli/brain/%s/.system_generated/logs/transcript.jsonl", old_home, gemini_sid),
		`{"type":"USER_INPUT","content":"<USER_REQUEST>hi</USER_REQUEST>"}` + "\n")
	bkt_write(fmt.tprintf("%s/.gemini/antigravity-cli/history.jsonl", old_home), fmt.tprintf(
		"{{\"conversationId\":\"%s\",\"workspace\":\"%s\",\"display\":\"hi\"}}\n{{\"conversationId\":\"unrelated\",\"workspace\":\"%s\",\"display\":\"skip\"}}\n",
		gemini_sid, old_proj, old_proj,
	))

	// Pre-existing Gemini history on target Mac (must be preserved during merge!)
	bkt_write(fmt.tprintf("%s/.gemini/antigravity-cli/history.jsonl", new_home),
		`{"conversationId":"existing-on-new","workspace":"/tmp/x","display":"keep me"}` + "\n")

	// Phone pairing files
	bkt_write(fmt.tprintf("%s/phone-access.token", old_phone), "secret-token-value\n")
	bkt_write(fmt.tprintf("%s/phone-devices.json", old_phone), `{"devices":[{"id":"ts-1"}]}`)

	// ── Export ──
	exp := backup_export(archive, Backup_Export_Opts{
		home      = old_home,
		data_dir  = old_data,
		phone_dir = old_phone,
	}, context.temp_allocator)
	testing.expect_value(t, exp.err, "")
	testing.expect_value(t, exp.manifest.chat_count, 1)
	testing.expect_value(t, exp.manifest.term_count, 1)
	testing.expect_value(t, exp.manifest.note_count, 1)
	testing.expect_value(t, exp.manifest.schedule_count, 1)
	testing.expect_value(t, exp.manifest.transcript_count, 3) // Claude + Codex + Gemini
	testing.expect(t, exp.manifest.phone_included, "phone pairing included")

	// ── Inspect ──
	insp, ierr := backup_inspect_file(archive, context.temp_allocator)
	testing.expect_value(t, ierr, "")
	testing.expect_value(t, insp.source_home, old_home)
	testing.expect_value(t, insp.transcript_count, 3)

	// ── Import into renamed home ──
	new_data := fmt.tprintf("%s/.diri-odin", new_home)
	imp := backup_import(archive, Backup_Import_Opts{
		to_home   = new_home,
		data_dir  = new_data,
		phone_dir = new_phone,
	}, context.temp_allocator)
	testing.expect_value(t, imp.err, "")
	testing.expect(t, imp.relocated, "home was relocated")
	testing.expect_value(t, imp.from_home, old_home)
	testing.expect_value(t, imp.to_home, new_home)

	// Verify state.json parses cleanly through real store_state_load with relocated paths
	st: Store_State
	defer store_state_destroy(&st)
	testing.expect(t, store_state_load(fmt.tprintf("%s/state.json", new_data), &st), "state.json loads")
	testing.expect_value(t, len(st.groups), 1)
	testing.expect_value(t, st.groups[0].path, new_proj)
	testing.expect_value(t, len(st.threads), 1)
	testing.expect_value(t, st.threads[0].cwd, new_proj)
	testing.expect_value(t, st.threads[0].remote_cwd, "/srv/my-app")
	testing.expect_value(t, st.threads[0].messages[0].text, fmt.tprintf("Look at %s", old_proj))
	testing.expect_value(t, st.threads[0].messages[0].attachments[0], fmt.tprintf("%s/.diri-odin/pasted-images/img1.png", new_home))

	// Verify terms/index.json + snapshot
	ti := bkt_read(fmt.tprintf("%s/terms/index.json", new_data))
	testing.expect(t, strings.contains(ti, `"boot":1`), "boot reset")
	testing.expect(t, strings.contains(ti, new_proj), "term cwd relocated")
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/terms/dt1.snap", new_data)), "SNAP-BYTES-XYZ")

	// Verify auxiliary files
	testing.expect(t, strings.contains(bkt_read(fmt.tprintf("%s/project-style.json", new_data)), new_proj), "project-style key relocated")
	testing.expect(t, strings.contains(bkt_read(fmt.tprintf("%s/spaces.json", new_data)), new_proj), "a space keeps its project")
	testing.expect(t, strings.contains(bkt_read(fmt.tprintf("%s/collapsed.json", new_data)), new_proj), "collapsed path relocated")
	testing.expect(t, strings.contains(bkt_read(fmt.tprintf("%s/notes/n1.json", new_data)), new_proj), "note project_path relocated")
	rs := bkt_read(fmt.tprintf("%s/remote-sessions.json", new_data))
	testing.expect(t, strings.contains(rs, fmt.tprintf(`"project":"%s"`, new_proj)), "remote local project relocated")
	testing.expect(t, strings.contains(rs, fmt.tprintf(`"cwd":"%s/remote"`, old_home)), "remote host cwd preserved")

	// Verify excluded files were NOT restored
	testing.expect(t, !os.exists(fmt.tprintf("%s/daemon.sock", new_data)), "daemon.sock excluded")
	testing.expect(t, !os.exists(fmt.tprintf("%s/search.sqlite", new_data)), "search.sqlite excluded")
	testing.expect(t, !os.exists(fmt.tprintf("%s/crashes/c1.crash", new_data)), "crashes excluded")

	// Verify Claude transcript moved to NEW encoded project directory + subagent + cwd rewritten
	new_cl_dir := mv.claude_project_dir(new_proj)
	cl_out := bkt_read(fmt.tprintf("%s/.claude/projects/%s/%s.jsonl", new_home, new_cl_dir, claude_sid))
	testing.expect(t, strings.contains(cl_out, fmt.tprintf(`"cwd":"%s"`, new_proj)), "Claude transcript relocated & cwd rewritten")
	cl_sub := bkt_read(fmt.tprintf("%s/.claude/projects/%s/%s/subagents/sub1.jsonl", new_home, new_cl_dir, claude_sid))
	testing.expect(t, strings.contains(cl_sub, fmt.tprintf(`"cwd":"%s"`, new_proj)), "Claude subagent relocated")

	// Verify Codex transcript restored + cwd rewritten
	cx_out := bkt_read(fmt.tprintf("%s/.codex/sessions/2026/12/17/rollout-2026-12-17T00-00-00-%s.jsonl", new_home, codex_sid))
	testing.expect(t, strings.contains(cx_out, fmt.tprintf(`"cwd":"%s"`, new_proj)), "Codex transcript relocated")

	// Verify Gemini transcript + merged history.jsonl
	gem_t := bkt_read(fmt.tprintf("%s/.gemini/antigravity-cli/brain/%s/.system_generated/logs/transcript.jsonl", new_home, gemini_sid))
	testing.expect(t, strings.contains(gem_t, "USER_INPUT"), "Gemini transcript restored")
	gem_h := bkt_read(fmt.tprintf("%s/.gemini/antigravity-cli/history.jsonl", new_home))
	testing.expect(t, strings.contains(gem_h, "existing-on-new"), "existing Gemini history preserved")
	testing.expect(t, strings.contains(gem_h, fmt.tprintf(`"workspace":"%s"`, new_proj)), "imported Gemini history relocated")
	testing.expect(t, !strings.contains(gem_h, `"unrelated"`), "unreferenced Gemini history excluded")

	// Verify phone pairing restored
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/phone-access.token", new_phone)), "secret-token-value\n")
}

@(test)
test_backup_worktree_roundtrip_and_pending :: proc(t: ^testing.T) {
	root := bkt_mktemp("wt")
	defer _ = os.remove_all(root)

	old_home := fmt.tprintf("%s/old-user", root)
	new_home := fmt.tprintf("%s/new-user", root)
	old_data := fmt.tprintf("%s/.diri-odin", old_home)
	new_data := fmt.tprintf("%s/.diri-odin", new_home)
	old_repo := fmt.tprintf("%s/code/demo", old_home)
	new_repo := fmt.tprintf("%s/code/demo", new_home)
	old_wt   := fmt.tprintf("%s/worktrees/demo-feat", old_data)
	new_wt   := fmt.tprintf("%s/worktrees/demo-feat", new_data)
	archive  := fmt.tprintf("%s/wt.diri-backup", root)

	// Set up source git repo + worktree with unpushed commit, staged edit, unstaged edit, untracked file
	backup_mkdirs_0700(old_repo)
	testing.expect(t, bkt_git(old_repo, "init", "-b", "main"))
	testing.expect(t, bkt_git(old_repo, "config", "user.email", "t@example.com"))
	testing.expect(t, bkt_git(old_repo, "config", "user.name", "Test"))
	bkt_write(fmt.tprintf("%s/base.txt", old_repo), "line1\n")
	testing.expect(t, bkt_git(old_repo, "add", "base.txt"))
	testing.expect(t, bkt_git(old_repo, "commit", "-m", "init"))

	backup_mkdirs_0700(fmt.tprintf("%s/worktrees", old_data))
	testing.expect(t, bkt_git(old_repo, "worktree", "add", "-b", "diri/feat", old_wt))
	bkt_write(fmt.tprintf("%s/committed.txt", old_wt), "unpushed commit\n")
	testing.expect(t, bkt_git(old_wt, "add", "committed.txt"))
	testing.expect(t, bkt_git(old_wt, "commit", "-m", "feat work"))
	bkt_write(fmt.tprintf("%s/staged.txt", old_wt), "staged content\n")
	testing.expect(t, bkt_git(old_wt, "add", "staged.txt"))
	bkt_write(fmt.tprintf("%s/base.txt", old_wt), "line1\nunstaged edit\n")
	bkt_write(fmt.tprintf("%s/untracked.txt", old_wt), "brand new file\n")

	bkt_write(fmt.tprintf("%s/state.json", old_data), fmt.tprintf(`{{"version":1,"groups":[],"threads":[{{"id":"t-w","cwd":"%s"}}]}}`, old_wt))

	// Export
	exp := backup_export(archive, Backup_Export_Opts{home = old_home, data_dir = old_data, no_phone = true}, context.temp_allocator)
	testing.expect_value(t, exp.err, "")
	testing.expect_value(t, exp.manifest.worktree_count, 1)

	// Import BEFORE repo is cloned on new Mac -> stashed in pending-worktrees
	imp := backup_import(archive, Backup_Import_Opts{to_home = new_home, data_dir = new_data}, context.temp_allocator)
	testing.expect_value(t, imp.err, "")
	testing.expect_value(t, imp.worktrees_restored, 0)
	testing.expect_value(t, len(imp.worktrees_pending), 1)
	testing.expect_value(t, backup_pending_worktree_count(new_data), 1)

	// Now clone the base repo to new_repo and run backup_apply_pending_worktrees!
	backup_mkdirs_0700(fmt.tprintf("%s/code", new_home))
	st, _, _, gerr := proc_exec({command = {"git", "clone", "--branch", "main", old_repo, new_repo}}, context.temp_allocator)
	testing.expect(t, gerr == nil && st.exited && st.exit_code == 0, "clone base repo")

	restored, still, aerr := backup_apply_pending_worktrees(new_data, context.temp_allocator)
	testing.expect_value(t, aerr, "")
	testing.expect_value(t, restored, 1)
	testing.expect_value(t, still, 0)
	testing.expect_value(t, backup_pending_worktree_count(new_data), 0)

	// Verify all four layers of worktree state survived!
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/committed.txt", new_wt)), "unpushed commit\n")
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/staged.txt", new_wt)), "staged content\n")
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/base.txt", new_wt)), "line1\nunstaged edit\n")
	testing.expect_value(t, bkt_read(fmt.tprintf("%s/untracked.txt", new_wt)), "brand new file\n")
}

@(test)
test_backup_corruption_and_force_guard :: proc(t: ^testing.T) {
	root := bkt_mktemp("guard")
	defer _ = os.remove_all(root)

	src_home := fmt.tprintf("%s/src", root)
	dst_home := fmt.tprintf("%s/dst", root)
	src_data := fmt.tprintf("%s/.diri-odin", src_home)
	dst_data := fmt.tprintf("%s/.diri-odin", dst_home)
	archive  := fmt.tprintf("%s/g.diri-backup", root)

	bkt_write(fmt.tprintf("%s/state.json", src_data), `{"version":1,"groups":[],"threads":[]}`)
	exp := backup_export(archive, Backup_Export_Opts{home = src_home, data_dir = src_data, no_phone = true}, context.temp_allocator)
	testing.expect_value(t, exp.err, "")

	// 1. Refuse to overwrite existing state.json without force
	bkt_write(fmt.tprintf("%s/state.json", dst_data), `{"version":1,"groups":[],"threads":[{"id":"old"}]}`)
	imp1 := backup_import(archive, Backup_Import_Opts{to_home = dst_home, data_dir = dst_data, force = false}, context.temp_allocator)
	testing.expect(t, len(imp1.err) > 0, "refuses overwrite without force")

	// 2. With force, backs up existing data_dir aside before activating imported state
	imp2 := backup_import(archive, Backup_Import_Opts{to_home = dst_home, data_dir = dst_data, force = true}, context.temp_allocator)
	testing.expect_value(t, imp2.err, "")
	testing.expect(t, len(imp2.backup_aside) > 0 && os.exists(fmt.tprintf("%s/state.json", imp2.backup_aside)), "previous state moved aside safely")

	// 3. Corrupt archive fails closed
	raw, _ := os.read_entire_file_from_path(archive, context.temp_allocator)
	corrupt := make([]u8, len(raw), context.temp_allocator)
	copy(corrupt, raw)
	corrupt[len(corrupt) - 5] ~= 0xFF
	bad_path := fmt.tprintf("%s/bad.diri-backup", root)
	_ = backup_write_file_private(bad_path, corrupt)
	imp3 := backup_import(bad_path, Backup_Import_Opts{to_home = dst_home, data_dir = dst_data, force = true}, context.temp_allocator)
	testing.expect(t, len(imp3.err) > 0, "corrupt archive rejected")
}

@(test)
test_wl_backup_onboarding_flow :: proc(t: ^testing.T) {
	defer wl_backup_reset()
	root := bkt_mktemp("wlbk")
	defer _ = os.remove_all(root)

	src_home := fmt.tprintf("%s/old-alice", root)
	dst_home := fmt.tprintf("%s/new-bob", root)
	src_data := fmt.tprintf("%s/.diri-odin", src_home)
	archive := fmt.tprintf("%s/ob.diri-backup", root)

	bkt_write(fmt.tprintf("%s/state.json", src_data), fmt.tprintf(`{{"version":1,"groups":[{{"name":"app","path":"%s/app"}}],"threads":[{{"id":"t-1","cwd":"%s/app"}}]}}`, src_home, src_home))
	exp := backup_export(archive, Backup_Export_Opts{home = src_home, data_dir = src_data, no_phone = true}, context.temp_allocator)
	testing.expect_value(t, exp.err, "")

	// Load valid backup targeting a different home -> Preview + reloc=true
	testing.expect(t, wl_backup_load_file(archive, dst_home), "valid archive loads into preview")
	testing.expect_value(t, g_wl_bk.phase, Wl_Backup_Phase.Preview)
	testing.expect(t, g_wl_bk.reloc, "relocation detected")
	testing.expect_value(t, g_wl_bk.manifest.chat_count, 1)
	testing.expect_value(t, g_wl_bk.to_home, dst_home)

	// Invalid file resets to Idle with an error message
	bad := fmt.tprintf("%s/not-a-backup.txt", root)
	bkt_write(bad, "hello")
	testing.expect(t, !wl_backup_load_file(bad, dst_home), "non-backup rejected")
	testing.expect_value(t, g_wl_bk.phase, Wl_Backup_Phase.Idle)
	testing.expect(t, len(g_wl_bk.err) > 0, "error surfaced")
}

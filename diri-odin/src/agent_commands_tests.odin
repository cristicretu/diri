package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
act_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-act-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
act_write :: proc(path, body: string) {
	if sl := strings.last_index_byte(path, '/'); sl > 0 do _ = os.make_directory_all(path[:sl])
	_ = os.write_entire_file(path, body)
}

@(private = "file")
act_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
act_names :: proc(items: []Agent_Command) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for &it, i in items {
		if i > 0 do strings.write_byte(&sb, ' ')
		strings.write_string(&sb, it.name)
	}
	return strings.to_string(sb)
}

@(private = "file")
act_find :: proc(items: []Agent_Command, name: string) -> ^Agent_Command {
	for &it in items do if it.name == name do return &it
	return nil
}

@(test)
test_agent_commands_frontmatter :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	name, desc, hint, ok := cmd_frontmatter_parse("---\nname: tidy\ndescription: \"Tidy up imports\"\nargument-hint: <file>\n---\nBODY: never read\n")
	testing.expect(t, ok)
	testing.expect_value(t, name, "tidy")
	testing.expect_value(t, desc, "Tidy up imports")
	testing.expect_value(t, hint, "<file>")

	_, desc, _, ok = cmd_frontmatter_parse("---\nname: x\ndescription: >\n  Folded over\n  two lines\nallowed-tools: Bash\n---\n")
	testing.expect(t, ok)
	testing.expect_value(t, desc, "Folded over two lines")

	_, _, _, ok = cmd_frontmatter_parse("# Just a prompt\nno front matter\n")
	testing.expect(t, !ok, "no front matter")
}

// Claude: project and user skills and commands (namespaced), nearest first; Codex: skills with
// their SKILL.md path, bundled ones included. Only front matter is used.
@(test)
test_agent_commands_disk_scan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := act_dir("scan")
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	proj := fmt.tprintf("%s/home/code/app", root)
	sub := fmt.tprintf("%s/src", proj)
	_ = os.make_directory_all(sub)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	act_write(fmt.tprintf("%s/.claude/skills/hello/SKILL.md", proj), "---\nname: hello\ndescription: Say hello\n---\nbody\n")
	act_write(fmt.tprintf("%s/.claude/commands/greet.md", proj), "---\ndescription: Greet someone\nargument-hint: <name>\n---\nGreet $ARGUMENTS\n")
	act_write(fmt.tprintf("%s/.claude/commands/git/sync.md", proj), "Sync without front matter\n")
	act_write(fmt.tprintf("%s/.claude/skills/hello/SKILL.md", home), "---\nname: hello\ndescription: User copy\n---\n")
	act_write(fmt.tprintf("%s/.claude/skills/notes/SKILL.md", home), "---\nname: notes\ndescription: Write notes\n---\n")
	act_write(fmt.tprintf("%s/.codex/skills/review/SKILL.md", proj), "---\nname: review\ndescription: Review a diff\n---\n")
	act_write(fmt.tprintf("%s/.codex/skills/.system/plan/SKILL.md", home), "---\nname: plan\ndescription: Make a plan\n---\n")

	cl := cmd_scan_disk_in("claude", sub, home, "", "")
	defer cmd_items_destroy(&cl)
	testing.expect_value(t, act_names(cl[:]), "hello git:sync greet notes") // name order within a folder; project before user
	if h := act_find(cl[:], "hello"); h != nil do testing.expect_value(t, h.desc, "Say hello")
	if g := act_find(cl[:], "greet"); g != nil do testing.expect_value(t, g.hint, "<name>")

	cx := cmd_scan_disk_in("codex", sub, home, "", "")
	defer cmd_items_destroy(&cx)
	testing.expect_value(t, act_names(cx[:]), "review plan compact")
	if r := act_find(cx[:], "review"); r != nil do testing.expect_value(t, r.path, fmt.tprintf("%s/.codex/skills/review/SKILL.md", proj))

	none := cmd_scan_disk_in("acp:opencode", sub, home, "", "")
	testing.expect_value(t, len(none), 0)
	delete(none)
}

// Codex plugins: enabled plugins in ~/.codex/config.toml are scanned from
// ~/.codex/plugins/cache/<marketplace>/<plugin>/<latest-version>/, matching Codex's own
// skills/list rules (both .codex-plugin and .claude-plugin manifests, numeric semver pick,
// custom skills dir, nested skills, and <plugin>:<skill> namespacing).
@(test)
test_agent_commands_codex_plugins_disk_scan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := act_dir("codex-plugins")
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	proj := fmt.tprintf("%s/home/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))

	act_write(fmt.tprintf("%s/.codex/config.toml", home), `
# Enabled plugins
plugins."inline@mkt".enabled = true

[plugins."pstack@pstack-claude"]
enabled = true # inline comment

[plugins."multi@mkt"]
enabled = true

[plugins.'claude-fmt@mkt']
enabled = true

[plugins."custom@mkt"]
enabled = true

[plugins."nomanifest@mkt"]
enabled = true

[plugins."disabled@pstack-claude"]
enabled = false
`)

	// Issue #1461 layout: ~/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md
	pstack := fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/pstack/1.0.0", home)
	act_write(fmt.tprintf("%s/.codex-plugin/plugin.json", pstack), `{"name":"pstack","version":"1.0.0","skills":"./skills/"}`)
	act_write(fmt.tprintf("%s/skills/poteto-mode/SKILL.md", pstack), "---\nname: poteto-mode\ndescription: Stacked PR workflow\n---\n")
	act_write(fmt.tprintf("%s/skills/fallback-name/SKILL.md", pstack), "---\ndescription: Uses dir name\n---\n")

	// Multiple versions: 1.10.0 beats 1.2.0 and 0.9.0.
	for ver in ([3]string{"0.9.0", "1.2.0", "1.10.0"}) {
		mv := fmt.tprintf("%s/.codex/plugins/cache/mkt/multi/%s", home, ver)
		act_write(fmt.tprintf("%s/.codex-plugin/plugin.json", mv), fmt.tprintf(`{{"name":"multi","version":"%s"}}`, ver))
		act_write(fmt.tprintf("%s/skills/s1/SKILL.md", mv), fmt.tprintf("---\nname: s1\ndescription: ver %s\n---\n", ver))
	}

	// Claude-format manifest (.claude-plugin/plugin.json) + nested skill dir + manifest name override.
	cf := fmt.tprintf("%s/.codex/plugins/cache/mkt/claude-fmt/1.0.0", home)
	act_write(fmt.tprintf("%s/.claude-plugin/plugin.json", cf), `{"name":"cf-ns","version":"1.0.0"}`)
	act_write(fmt.tprintf("%s/skills/group/deep/SKILL.md", cf), "---\nname: deep\ndescription: Nested skill\n---\n")

	// Custom skills path + traversal guard.
	cu := fmt.tprintf("%s/.codex/plugins/cache/mkt/custom/1.0.0", home)
	act_write(fmt.tprintf("%s/.codex-plugin/plugin.json", cu), `{"name":"custom","version":"1.0.0","skills":["../escape","./my-skills/"]}`)
	act_write(fmt.tprintf("%s/my-skills/hello/SKILL.md", cu), "---\nname: hello\ndescription: Custom dir\n---\n")

	// Inline dotted key in config.toml.
	inl := fmt.tprintf("%s/.codex/plugins/cache/mkt/inline/1.0.0", home)
	act_write(fmt.tprintf("%s/.codex-plugin/plugin.json", inl), `{"name":"inline","version":"1.0.0"}`)
	act_write(fmt.tprintf("%s/skills/run/SKILL.md", inl), "---\nname: run\ndescription: Inline config\n---\n")

	// Ignored: no manifest, disabled, unlisted.
	act_write(fmt.tprintf("%s/.codex/plugins/cache/mkt/nomanifest/1.0.0/skills/x/SKILL.md", home), "---\nname: x\n---\n")
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/disabled/1.0.0/.codex-plugin/plugin.json", home), `{"name":"disabled"}`)
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/disabled/1.0.0/skills/off/SKILL.md", home), "---\nname: off\n---\n")
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/unlisted/1.0.0/.codex-plugin/plugin.json", home), `{"name":"unlisted"}`)
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/unlisted/1.0.0/skills/nope/SKILL.md", home), "---\nname: nope\n---\n")

	cx := cmd_scan_disk_in("codex", proj, home, "", "")
	defer cmd_items_destroy(&cx)

	if pm := act_find(cx[:], "pstack:poteto-mode"); testing.expect(t, pm != nil, "pstack:poteto-mode found") {
		testing.expect_value(t, pm.desc, "Stacked PR workflow")
		testing.expect_value(t, pm.path, fmt.tprintf("%s/skills/poteto-mode/SKILL.md", pstack))
	}
	testing.expect(t, act_find(cx[:], "pstack:fallback-name") != nil, "folder name fallback")
	if m := act_find(cx[:], "multi:s1"); testing.expect(t, m != nil, "multi version found") {
		testing.expect_value(t, m.desc, "ver 1.10.0")
	}
	testing.expect(t, act_find(cx[:], "cf-ns:deep") != nil, ".claude-plugin + nested skill + manifest name")
	testing.expect(t, act_find(cx[:], "custom:hello") != nil, "custom skills dir")
	testing.expect(t, act_find(cx[:], "inline:run") != nil, "inline dotted config key")
	testing.expect(t, act_find(cx[:], "nomanifest:x") == nil, "no manifest ignored")
	testing.expect(t, act_find(cx[:], "disabled:off") == nil, "disabled plugin ignored")
	testing.expect(t, act_find(cx[:], "unlisted:nope") == nil, "unlisted plugin ignored")
}

// Namespaced plugin skills from skills/list, boundary ranking on "/poteto", namespace filtering
// on "/pstack:", long skill name completion without truncation, and turn skill extraction.
@(test)
test_agent_commands_codex_plugin_autocomplete_and_dispatch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	res, _ := json.parse_string(`{"data":[{"cwd":"/p","errors":[],"skills":[
		{"name":"prototype-test-tool","description":"Run prototype harness","path":"/u/proto/SKILL.md","scope":"user","enabled":true,"pluginId":null},
		{"name":"pstack:poteto-mode","description":"Stacked PR workflow","path":"/u/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md","scope":"user","enabled":true,"pluginId":"pstack@pstack-claude"},
		{"name":"stack-rebase","description":"Rebase stack","path":"/u/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/stack-rebase/SKILL.md","scope":"user","enabled":true,"pluginId":"pstack@pstack-claude"},
		{"name":"openai-templates:artifact-template-investment-committee-memorandum-long","description":"Long template","path":"/u/long/SKILL.md","scope":"user","enabled":true,"pluginId":"openai-templates@openai-curated-remote"}
	]}]}`, allocator = context.temp_allocator)
	cx := cmd_from_codex_skills(res.(json.Object))
	defer cmd_items_destroy(&cx)
	testing.expect(t, act_find(cx[:], "pstack:poteto-mode") != nil)
	testing.expect(t, act_find(cx[:], "pstack:stack-rebase") != nil, "unprefixed pluginId skill gets namespaced")

	out: [MENTION_POPUP_MAX]Mention_Candidate
	n := slash_build_candidates(cx[:], "poteto", out[:])
	testing.expect(t, n >= 1)
	testing.expect_value(t, mention_candidate_handle(&out[0]), "/pstack:poteto-mode")

	n = slash_build_candidates(cx[:], "pstack:", out[:])
	testing.expect_value(t, n, 2)
	testing.expect_value(t, mention_candidate_handle(&out[0]), "/pstack:poteto-mode")
	testing.expect_value(t, mention_candidate_handle(&out[1]), "/pstack:stack-rebase")

	// Long >64-byte namespaced plugin skill completes intact without truncation.
	f: Text_Field
	_ = field_append_text(&f, "/memorandum", false)
	st: Mention_Popup_State
	st.candidate_count = slash_build_candidates(cx[:], "memorandum", st.candidates[:])
	st.open, st.trigger_end = true, len("/memorandum")
	testing.expect(t, mention_popup_handle_key(&st, &f, .Tab))
	testing.expect_value(t, field_str(&f), "/openai-templates:artifact-template-investment-committee-memorandum-long ")

	// Dispatching a Codex message with `/pstack:poteto-mode` extracts the skill and its cache path.
	cwd := "/diri-test/codex-plugin-dispatch"
	{
		context.allocator = runtime.heap_allocator()
		cached := cmd_from_codex_skills(res.(json.Object))
		sync.guard(&g_cmd_daemon.mu)
		_ = cmd_cache_put(&g_cmd_daemon, "codex", cwd, cached, true)
	}
	sks := cmd_codex_skills_in("please run /pstack:poteto-mode on this", cwd)
	testing.expect_value(t, len(sks), 1)
	if len(sks) == 1 {
		testing.expect_value(t, sks[0].name, "pstack:poteto-mode")
		testing.expect_value(t, sks[0].path, "/u/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md")
	}
}

// Enabling a Codex plugin in config.toml after an earlier turn invalidates the cached Codex list.
@(test)
test_agent_commands_codex_config_mtime_invalidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	root := act_dir("codex-mtime")
	defer os.remove_all(root)
	ch := fmt.tprintf("%s/codex", root)
	cwd := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", cwd))
	prev := strings.clone(os.get_env("CODEX_HOME", context.temp_allocator), context.temp_allocator)
	_ = os.set_env("CODEX_HOME", ch)
	defer {
		if len(prev) > 0 do _ = os.set_env("CODEX_HOME", prev)
		else do _ = os.unset_env("CODEX_HOME")
	}

	// Simulate an earlier Codex turn cached before the plugin was enabled.
	{
		context.allocator = runtime.heap_allocator()
		sync.guard(&g_cmd_daemon.mu)
		e := cmd_cache_put(&g_cmd_daemon, "codex", cwd, make([dynamic]Agent_Command), true)
		e.at_ms = live_now_ms() - CMD_DISK_TTL_MS - 1000
		e.config_mtime_ns = 0
	}

	// Now install and enable pstack in config.toml.
	pstack := fmt.tprintf("%s/plugins/cache/pstack-claude/pstack/1.0.0", ch)
	act_write(fmt.tprintf("%s/config.toml", ch), "[plugins.\"pstack@pstack-claude\"]\nenabled = true\n")
	act_write(fmt.tprintf("%s/.codex-plugin/plugin.json", pstack), `{"name":"pstack","version":"1.0.0","skills":"./skills/"}`)
	act_write(fmt.tprintf("%s/skills/poteto-mode/SKILL.md", pstack), "---\nname: poteto-mode\ndescription: Stacked PR workflow\n---\n")

	sync.guard(&g_cmd_daemon.mu)
	e := cmd_daemon_list("codex", cwd)
	testing.expect(t, e != nil && act_find(e.items[:], "pstack:poteto-mode") != nil, "rescan picks up newly enabled plugin")
}

CMD_TEST_CLAUDE_COMMANDS :: `[{"name":"hello","description":"Say hello (project)","argumentHint":"","descriptionEnding":" (project)"},{"name":"compact","description":"Free up context by summarizing the conversation so far","argumentHint":"<optional custom summarization instructions>","builtin":true},{"name":"model","description":"Set the AI model for Claude Code","builtin":true},{"name":"code-review","description":"Review the current diff, or a PR, for bugs, at length","menuDescription":"Review the current diff or a PR for bugs","builtin":true},{"name":"doctor","description":"Health-check","builtin":true},{"name":"__remote-workflow","description":"internal","builtin":true},{"name":"agents","description":"(removed) Ask Claude","builtin":true}]`
CMD_TEST_CLAUDE_INIT :: `{"type":"system","subtype":"init","session_id":"s","slash_commands":["hello","compact","model","code-review","doctor"],"terminal_slash_commands":["doctor","color"],"skills":["hello","code-review"]}`

// What Claude's `initialize` answer and init line become, and what the app is sent.
@(test)
test_agent_commands_claude_lists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Agent_Cmd_Cache
	defer cmd_cache_reset(&c)
	v, _ := json.parse_string(CMD_TEST_CLAUDE_COMMANDS, allocator = context.temp_allocator)
	e := cmd_cache_put(&c, "claude", "/p/", cmd_from_claude_commands(v.(json.Array), nil), true)
	testing.expect_value(t, e.cwd, "/p")
	if h := act_find(e.items[:], "hello"); h != nil do testing.expect_value(t, h.desc, "Say hello")
	if r := act_find(e.items[:], "code-review"); r != nil do testing.expect_value(t, r.desc, "Review the current diff or a PR for bugs")
	iv, _ := json.parse_string(CMD_TEST_CLAUDE_INIT, allocator = context.temp_allocator)
	testing.expect(t, cmd_claude_init(&c, e, iv.(json.Object)), "init changes the list")
	testing.expect(t, act_find(e.items[:], "doctor") == nil, "terminal-only command dropped")
	if r := act_find(e.items[:], "code-review"); r != nil do testing.expect(t, r.skill)

	ev := cmd_event_json(e)
	obj, _ := json.parse_string(ev, allocator = context.temp_allocator)
	sent := make([dynamic]string, context.temp_allocator)
	for it in obj.(json.Object)["items"].(json.Array) do append(&sent, json_obj_str(it.(json.Object), "name", ""))
	testing.expect_value(t, strings.join(sent[:], " ", context.temp_allocator), "hello compact code-review")

	// A later `initialize` answer already knows what needs the terminal.
	again := cmd_from_claude_commands(v.(json.Array), c.terminal[:])
	testing.expect(t, act_find(again[:], "doctor") == nil)
	cmd_items_destroy(&again)

	// An older CLI without `initialize`: names from the line, descriptions from disk.
	disk := make([dynamic]Agent_Command)
	append(&disk, Agent_Command{name = strings.clone("hello"), desc = strings.clone("From disk"), hint = strings.clone(""), path = strings.clone("")})
	old := cmd_cache_put(&c, "claude", "/q", disk, false)
	testing.expect(t, cmd_claude_init(&c, old, iv.(json.Object)))
	testing.expect(t, old.from_agent)
	testing.expect_value(t, act_names(old.items[:]), "hello compact model code-review")
	if h := act_find(old.items[:], "hello"); h != nil do testing.expect_value(t, h.desc, "From disk")
}

@(test)
test_agent_commands_codex_and_acp_lists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	res, _ := json.parse_string(`{"data":[{"cwd":"/p","errors":[],"skills":[{"name":"tidy","description":"Long description","shortDescription":"Tidy imports","path":"/p/.codex/skills/tidy/SKILL.md","scope":"repo","enabled":true},{"name":"off","description":"x","path":"/x","scope":"user","enabled":false},{"name":"brand","description":"d","interface":{"shortDescription":"Branded"},"path":"/b/SKILL.md","scope":"system","enabled":true}]}]}`, allocator = context.temp_allocator)
	cx := cmd_from_codex_skills(res.(json.Object))
	defer cmd_items_destroy(&cx)
	testing.expect_value(t, act_names(cx[:]), "tidy brand compact")
	testing.expect_value(t, cx[0].desc, "Tidy imports")
	testing.expect_value(t, cx[0].path, "/p/.codex/skills/tidy/SKILL.md")
	testing.expect_value(t, cx[1].desc, "Branded")

	upd, _ := json.parse_string(`{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"init","description":"Create AGENTS.md","input":null},{"name":"review","description":"Review changes","input":{"hint":"<target>"}},{"name":"bad name","description":"spaces are not a command"}]}`, allocator = context.temp_allocator)
	acp := cmd_from_acp(upd.(json.Object))
	defer cmd_items_destroy(&acp)
	testing.expect_value(t, act_names(acp[:]), "init review")
	testing.expect_value(t, acp[1].hint, "<target>")

	testing.expect_value(t, agent_commands_key(model_spec_by_id("claude-opus-5-5")), "claude")
	testing.expect_value(t, agent_commands_key(Model_Spec{id = "acp:opencode/anthropic/x", provider = .Acp}), "acp:opencode")
	testing.expect_value(t, agent_commands_key(Model_Spec{id = "gemini-x", provider = .Gemini}), "gemini")
}

// Codex: every "/name" of a skill in the message runs it, not just one at the start; paths and
// unknown names stay text.
@(test)
test_agent_commands_codex_skills_anywhere :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cwd := "/diri-test/codex-skills-anywhere"
	{
		context.allocator = runtime.heap_allocator()
		items := make([dynamic]Agent_Command)
		append(&items, Agent_Command{name = strings.clone("tidy"), desc = strings.clone(""), hint = strings.clone(""), path = strings.clone("/p/tidy/SKILL.md")})
		append(&items, Agent_Command{name = strings.clone("lint"), desc = strings.clone(""), hint = strings.clone(""), path = strings.clone("/p/lint/SKILL.md")})
		sync.guard(&g_cmd_daemon.mu)
		_ = cmd_cache_put(&g_cmd_daemon, "codex", cwd, items, true)
	}
	names :: proc(sk: []Agent_Command) -> string {
		ns := make([dynamic]string, context.temp_allocator)
		for s in sk do append(&ns, s.name)
		return strings.join(ns[:], " ", context.temp_allocator)
	}
	testing.expect_value(t, names(cmd_codex_skills_in("/tidy now", cwd)), "tidy")
	testing.expect_value(t, names(cmd_codex_skills_in("fix it then /lint and\n/tidy, done", cwd)), "lint")
	testing.expect_value(t, names(cmd_codex_skills_in("fix it then /lint and\n/tidy /tidy", cwd)), "lint tidy")
	testing.expect_value(t, names(cmd_codex_skills_in("see src/tidy and /nope", cwd)), "")
}

@(private = "file")
act_items :: proc() -> [dynamic]Agent_Command {
	items := make([dynamic]Agent_Command)
	add :: proc(items: ^[dynamic]Agent_Command, name, desc: string) {
		append(items, Agent_Command{name = strings.clone(name), desc = strings.clone(desc), hint = strings.clone(""), path = strings.clone("")})
	}
	add(&items, "skill-creator", "Create or update a skill")
	add(&items, "compact", "Free up context by summarizing the conversation so far")
	add(&items, "code-review", "Review the current diff or a PR for bugs")
	add(&items, "context", "Show current context usage")
	add(&items, "security-review", "Complete a security review of the pending changes")
	add(&items, "init", "Initialize a new CLAUDE.md file with codebase documentation")
	return items
}

// "/" starting a word, anywhere in the message (not inside a path); name matches rank
// above description matches; Tab completes "/name " and the cursor lands after the space.
@(test)
test_slash_menu_query_filter_complete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	q, at, ok := slash_query_at_cursor("/rev", 4)
	testing.expect(t, ok && q == "rev" && at == 0)
	q, at, ok = slash_query_at_cursor(" /rev", 5)
	testing.expect(t, ok && q == "rev" && at == 1, "leading space")
	q, at, ok = slash_query_at_cursor("fix /rev", 8)
	testing.expect(t, ok && q == "rev" && at == 4, "mid-text")
	q, at, ok = slash_query_at_cursor("fix\n/rev now", 8)
	testing.expect(t, ok && q == "rev" && at == 4, "after a line break, cursor mid-text")
	_, _, ok = slash_query_at_cursor("/review now", 11)
	testing.expect(t, !ok, "past the name")
	_, _, ok = slash_query_at_cursor("open src/main", 13)
	testing.expect(t, !ok, "a path")
	_, _, ok = slash_query_at_cursor("open src/", 9)
	testing.expect(t, !ok, "a path, nothing after the slash")
	q, _, ok = slash_query_at_cursor("/", 1)
	testing.expect(t, ok && q == "")

	items := act_items()
	defer cmd_items_destroy(&items)
	out: [MENTION_POPUP_MAX]Mention_Candidate
	n := slash_build_candidates(items[:], "", out[:])
	testing.expect_value(t, n, 6)
	testing.expect_value(t, mention_candidate_handle(&out[0]), "/skill-creator") // the agent's order
	n = slash_build_candidates(items[:], "rev", out[:])
	testing.expect(t, n >= 2)
	testing.expect_value(t, mention_candidate_handle(&out[0]), "/code-review")
	testing.expect_value(t, mention_candidate_handle(&out[1]), "/security-review")
	n = slash_build_candidates(items[:], "summar", out[:])
	testing.expect_value(t, n, 1)
	testing.expect_value(t, mention_candidate_handle(&out[0]), "/compact") // by its description
	testing.expect_value(t, mention_candidate_subtitle(&out[0]), "Free up context by summarizing the conversation so far")
	testing.expect_value(t, slash_build_candidates(items[:], "zzz", out[:]), 0)

	f: Text_Field
	_ = field_append_text(&f, "/cod", false)
	st: Mention_Popup_State
	st.candidate_count = slash_build_candidates(items[:], "cod", st.candidates[:])
	st.open, st.trigger_end = true, 4
	testing.expect(t, mention_popup_handle_key(&st, &f, .Tab))
	testing.expect_value(t, field_str(&f), "/code-review ")
	testing.expect_value(t, field_cursor(&f), len("/code-review "))
	testing.expect(t, !st.open)

	// Enter completes too; text after the cursor stays.
	field_clear(&f)
	_ = field_append_text(&f, "/co main", false)
	f.cursor = 3
	st.candidate_count = slash_build_candidates(items[:], "co", st.candidates[:])
	st.open, st.trigger_end, st.selected = true, 3, 0
	testing.expect(t, mention_popup_handle_key(&st, &f, .Down))
	testing.expect(t, mention_popup_handle_key(&st, &f, .Enter))
	testing.expect_value(t, field_str(&f), fmt.tprintf("%s main", mention_candidate_handle(&st.candidates[1])))

	// Mid-message: only the "/query" is replaced; the text around it stays.
	field_clear(&f)
	_ = field_append_text(&f, "please /cod then push", false)
	f.cursor = len("please /cod")
	st.candidate_count = slash_build_candidates(items[:], "cod", st.candidates[:])
	st.open, st.trigger_start, st.trigger_end, st.selected = true, len("please "), len("please /cod"), 0
	testing.expect(t, mention_popup_handle_key(&st, &f, .Tab))
	testing.expect_value(t, field_str(&f), "please /code-review then push")
	testing.expect_value(t, field_cursor(&f), len("please /code-review "))
}

// The composer opens the menu from what the daemon sent for its agent and folder, and shows
// nothing when there is no list.
@(test)
test_slash_menu_composer_popup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	agent, cwd, ok := slash_composer_source(&g_app)
	testing.expect(t, ok)
	st: Mention_Popup_State
	mention_popup_sync(&st, "/", 1)
	had := cmd_cache_find(&g_cmd_gui, agent, cwd) != nil
	if !had {
		testing.expect(t, st.open && st.candidate_count == (agent == "claude" ? 2 : 1), "built-in /mcp is always offered, /ultrareview with Claude")
		if st.candidate_count >= 1 do testing.expect_value(t, mention_candidate_handle(&st.candidates[0]), "/mcp")
		if st.candidate_count >= 2 do testing.expect_value(t, mention_candidate_handle(&st.candidates[1]), "/ultrareview")
	}

	ev := Agent_Cmd_Entry{agent = agent, cwd = cwd, items = act_items()}
	defer cmd_items_destroy(&ev.items)
	obj, _ := json.parse_string(cmd_event_json(&ev), allocator = context.temp_allocator)
	cmd_client_apply(obj.(json.Object))
	mention_popup_sync(&st, "/sec", 4)
	testing.expect(t, st.open && st.candidate_count >= 1)
	testing.expect_value(t, mention_candidate_handle(&st.candidates[0]), "/security-review")
	mention_popup_sync(&st, "/sec ", 5)
	testing.expect(t, !st.open, "a space ends the name")
	mention_popup_sync(&st, "@", 1)
	testing.expect(t, st.open && mention_candidate_kind(&st.candidates[0]) != .Command, "@ is still the agent picker")
}

// Claude, the way daemon_launch_thread_turn starts it: the typed "/hello world" goes out as the
// text of a stream-json user message (Claude Code expands it), then `initialize`; the answer and
// the init line become the "/" list for the folder.
@(private = "file")
ACT_FAKE_CLAUDE :: `#!/bin/bash
read -r first; printf '%s\n' "$first" > "@D@/first.json"
read -r second; printf '%s\n' "$second" > "@D@/second.json"
echo '{"type":"control_response","response":{"subtype":"success","request_id":"diri-init-1","response":{"commands":@C@}}}'
echo '@I@'
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]},"session_id":"s"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"s"}'
`

@(test)
test_agent_commands_claude_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := act_dir("claude")
	defer os.remove_all(dir)
	body, _ := strings.replace_all(ACT_FAKE_CLAUDE, "@D@", dir, context.temp_allocator)
	body, _ = strings.replace_all(body, "@C@", CMD_TEST_CLAUDE_COMMANDS, context.temp_allocator)
	body, _ = strings.replace_all(body, "@I@", CMD_TEST_CLAUDE_INIT, context.temp_allocator)
	script := fmt.tprintf("%s/claude", dir)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cl"), title = strings.clone("C"), model_id = strings.clone("claude-opus-5-5"), cwd = strings.clone(dir), group_idx = -1})
	th := &d.state.threads[0]
	prompt := build_effective_prompt(th, .Claude, "/hello world", context.temp_allocator) // before the turn is appended, as at launch
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone("/hello world")})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	spec := model_spec_by_id(th.model_id)
	argv := []cstring{strings.clone_to_cstring(script, context.temp_allocator), nil}
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = 1, provider = .Claude, model_id = strings.clone(th.model_id), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	job := &d.jobs[0]
	live_begin(job, "k1", spec)
	testing.expect(t, ask_job_send_prompt(job, prompt, "k1"))
	testing.expect(t, live_claude_ask_commands(job))

	listed :: proc(dir: string) -> bool {
		sync.guard(&g_cmd_daemon.mu)
		e := cmd_cache_find(&g_cmd_daemon, "claude", dir)
		return e != nil && e.from_agent && act_find(e.items[:], "doctor") == nil && len(e.items) > 0
	}
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 20_000 && !listed(dir) {
		daemon_drain_job_pipes(&d, &d.jobs[0])
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, listed(dir), "list kept for the folder")
	first := act_read(fmt.tprintf("%s/first.json", dir))
	testing.expect(t, strings.contains(first, `"content":[{"type":"text","text":"/hello world"}]`), first)
	testing.expect(t, strings.contains(act_read(fmt.tprintf("%s/second.json", dir)), `"request":{"subtype":"initialize"}`), "initialize asked")

	// The app asks; it gets the list without what Diri hides.
	sync.lock(&g_cmd_daemon.mu)
	e := cmd_daemon_list("claude", dir)
	ev := cmd_event_json(e)
	sync.unlock(&g_cmd_daemon.mu)
	testing.expect(t, strings.contains(ev, `"name":"hello"`) && strings.contains(ev, `"name":"compact"`), ev)
	testing.expect(t, !strings.contains(ev, `"name":"model"`) && !strings.contains(ev, `"name":"doctor"`), ev)
}

// ── Screenshots ──────────────────────────────────────────────────────────────

// PNGs: odin test ... -define:SLASH_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_slash_menu_png
SLASH_PNG_OUT :: #config(SLASH_PNG_OUT, "")

@(test)
test_slash_menu_png :: proc(t: ^testing.T) {
	when SLASH_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	W, H :: f32(720), f32(420)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(SLASH_PNG_OUT)
	app := &g_app
	spec := model_spec_by_id("claude-opus-5-5")
	items := act_items()
	defer cmd_items_destroy(&items)
	Shot :: struct {name, draft: string, menu: bool}
	shots := [?]Shot{{"before", "/skill-creator", false}, {"open", "/", true}, {"filtered", "/rev", true}, {"mid-main", "Fix the flaky test, then /rev", false}, {"mid", "Fix the flaky test, then /rev", true}}
	for s in shots {
		for dark in ([2]bool{true, false}) {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			field_clear(&app.composer_field)
			_ = field_append_text(&app.composer_field, s.draft, true)
			r := Rect{40, H - 110, W - 80, 72}
			ime: [4]f32
			_, _, _, _ = draw_ff_input_message(&dl, r, &app.composer_field, "", "Claude Opus 5.5", spec.logo_id, false, true, false, 1, &th, .Default, -1, -1, false, &ime, nil, nil, &app.voice, &app.composer_voice_hit)
			if s.menu {
				st: Mention_Popup_State
				q, _, _ := slash_query_at_cursor(s.draft, len(s.draft))
				st.candidate_count = slash_build_candidates(items[:], q, st.candidates[:])
				st.open = true
				st.open_sp.value = 1
				warm := make([]Quad, 4096, context.temp_allocator)
				for _ in 0 ..< 40 {
					wdl := Draw_List{quads = raw_data(warm), cap = i32(len(warm))}
					_, _ = draw_mention_autocomplete_popup(&wdl, &st, r, &th, -1, -1, 0.05) // the highlight settles
				}
				_, _ = draw_mention_autocomplete_popup(&dl, &st, r, &th, -1, -1, 0.05)
			}
			field_clear(&app.composer_field)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/slash-%s-%s.png", SLASH_PNG_OUT, s.name, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
	}
}

@(test)
test_slash_menu_codex_plugins_png :: proc(t: ^testing.T) {
	when SLASH_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	W, H :: f32(720), f32(420)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(SLASH_PNG_OUT)

	root := act_dir("codex-png")
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	proj := fmt.tprintf("%s/home/repo", root)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	act_write(fmt.tprintf("%s/.codex/skills/code-review/SKILL.md", proj), "---\nname: code-review\ndescription: Review the current diff for bugs\n---\n")
	act_write(fmt.tprintf("%s/.codex/skills/prototype-test-tool/SKILL.md", home), "---\nname: prototype-test-tool\ndescription: Run prototype test harness\n---\n")
	act_write(fmt.tprintf("%s/.codex/skills/.system/skill-creator/SKILL.md", home), "---\nname: skill-creator\ndescription: Create or update a skill\n---\n")
	act_write(fmt.tprintf("%s/.codex/config.toml", home), "[plugins.\"pstack@pstack-claude\"]\nenabled = true\n\n[plugins.\"incident-io@incident-io-skills\"]\nenabled = true\n")
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/pstack/1.0.0/.codex-plugin/plugin.json", home), `{"name":"pstack","version":"1.0.0","skills":"./skills/"}`)
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md", home), "---\nname: poteto-mode\ndescription: Stacked PR workflow mode for pstack\n---\n")
	act_write(fmt.tprintf("%s/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/stack-rebase/SKILL.md", home), "---\nname: stack-rebase\ndescription: Rebase the current pstack branch stack\n---\n")
	act_write(fmt.tprintf("%s/.codex/plugins/cache/incident-io-skills/incident-io/1.20261217.1082/.codex-plugin/plugin.json", home), `{"name":"incident-io","version":"1.20261217.1082","skills":"./skills/"}`)
	act_write(fmt.tprintf("%s/.codex/plugins/cache/incident-io-skills/incident-io/1.20261217.1082/skills/postmortem/SKILL.md", home), "---\nname: postmortem\ndescription: Draft an incident postmortem from timeline\n---\n")

	items := cmd_scan_disk_in("codex", proj, home, "", "")
	defer cmd_items_destroy(&items)
	app := &g_app
	spec := model_spec_by_id("codex")
	Shot :: struct {name, draft: string}
	shots := [?]Shot{{"codex-open", "/"}, {"codex-poteto", "/poteto"}, {"codex-pstack", "/pstack:"}}
	for s in shots {
		for dark in ([2]bool{true, false}) {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			field_clear(&app.composer_field)
			_ = field_append_text(&app.composer_field, s.draft, true)
			r := Rect{40, H - 110, W - 80, 72}
			ime: [4]f32
			_, _, _, _ = draw_ff_input_message(&dl, r, &app.composer_field, "", "Codex", spec.logo_id, false, true, false, 1, &th, .Default, -1, -1, false, &ime, nil, nil, &app.voice, &app.composer_voice_hit)
			st: Mention_Popup_State
			q, _, _ := slash_query_at_cursor(s.draft, len(s.draft))
			st.candidate_count = slash_build_candidates(items[:], q, st.candidates[:])
			if st.candidate_count > 0 {
				st.open = true
				st.open_sp.value = 1
				warm := make([]Quad, 4096, context.temp_allocator)
				for _ in 0 ..< 40 {
					wdl := Draw_List{quads = raw_data(warm), cap = i32(len(warm))}
					_, _ = draw_mention_autocomplete_popup(&wdl, &st, r, &th, -1, -1, 0.05)
				}
				_, _ = draw_mention_autocomplete_popup(&dl, &st, r, &th, -1, -1, 0.05)
			}
			field_clear(&app.composer_field)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/%s-%s.png", SLASH_PNG_OUT, s.name, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
	}
}

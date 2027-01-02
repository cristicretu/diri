package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Trimmed real answers of `codex app-server` (0.172): model/list may arrive before account/read.
CODEX_FIXTURE_LIVE :: `{"id":1,"result":{"userAgent":"diri/0.172.0"}}
{"method":"remoteControl/status/changed","params":{"status":"disabled"}}
{"id":3,"result":{"data":[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","displayName":"GPT-6.3-Astra","hidden":false,"isDefault":true,"supportedReasoningEfforts":[{"reasoningEffort":"low","description":""},{"reasoningEffort":"xhigh","description":""},{"reasoningEffort":"bogus","description":""}],"defaultReasoningEffort":"low"},{"id":"codex-auto-review","model":"codex-auto-review","displayName":"Codex Auto Review","hidden":true,"supportedReasoningEfforts":[]}],"nextCursor":null}}
{"id":2,"result":{"account":{"type":"chatgpt","email":"a@example.com","planType":"pro"},"requiresOpenaiAuth":true}}
`
@(private = "file")
CODEX_FIXTURE_SIGNED_OUT :: `{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}
{"id":3,"result":{"data":[{"id":"gpt-6.3-astra","model":"gpt-6.3-astra","displayName":"GPT-6.3-Astra","hidden":false,"supportedReasoningEfforts":[]}],"nextCursor":null}}
`
@(private = "file")
CLAUDE_FIXTURE_SIGNED_OUT :: `{"type":"control_response","response":{"subtype":"success","request_id":"diri-models","response":{"models":[{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5"}],"account":{"tokenSource":"none","apiProvider":"firstParty"}}}}
`

@(private = "file")
mr_entries :: proc(p: Agent_Provider, prefix: string, n: int) -> []Model_Entry {
	out := make([]Model_Entry, n, context.temp_allocator)
	for &e, i in out do e = Model_Entry{id = fmt.tprintf("%s-%d", prefix, i), label = fmt.tprintf("%s %d", prefix, i), provider = p, listed = true}
	return out
}

@(private = "file")
mr_listed :: proc(b: ^Model_Bank, p: Agent_Provider) -> (n: int) {
	for s in b.specs[:b.listed] do if s.provider == p do n += 1
	return
}

@(test)
test_models_every_listed_model_is_kept :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := strings.repeat("x", 100, context.temp_allocator)
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 200, context.temp_allocator)
	append(&per[.Codex], ..mr_entries(.Codex, "gpt", 150))
	append(&per[.Codex], Model_Entry{id = long, provider = .Codex, listed = true}, Model_Entry{id = "gpt-3", label = "again", provider = .Codex, listed = true})
	append(&per[.Claude], Model_Entry{id = "old", provider = .Claude}, Model_Entry{id = "new", label = "New", provider = .Claude, listed = true})
	b := model_bank_build(&per, {}, 7)
	defer free(b) // one allocation, strings and all
	testing.expect_value(t, mr_listed(b, .Codex), 151)
	testing.expect_value(t, b.count, 153)
	testing.expect_value(t, b.specs[0].id, "new")
	testing.expect_value(t, b.specs[b.count - 1].id, "old")
	testing.expect_value(t, b.specs[4].label, "gpt 3")
	testing.expect_value(t, b.specs[b.listed - 1].id, long)
	testing.expect_value(t, b.specs[b.listed - 1].short, long)
}

@(test)
test_models_due :: proc(t: ^testing.T) {
	now := i64(1_000_000)
	src := Model_Source{now - 60, 11, 22}
	same := Model_Look{account = 11, cli = 22}
	Case :: struct {status: Model_Provider_Status, src: Model_Source, look: Model_Look, newer, force: bool, tried: i64, switched, ask: bool}
	for c, i in ([?]Case{
		{.Ok, src, same, false, false, 0, false, false},                                   // fresh
		{.Ok, src, same, false, true, now, false, true},                                   // a CLI just updated itself
		{.Ok, src, {account = 12, cli = 22}, false, false, now - 1, true, true},            // another account
		{.Ok, src, {account = 11, cli = 23}, false, false, now - 1, false, true},           // a new CLI build
		{.Ok, {now - MODEL_CACHE_TTL_SECS, 11, 22}, same, false, false, 0, false, true},   // an hour old
		{.Ok, {now - MODEL_CACHE_TTL_SECS, 11, 22}, same, false, false, now - 60, false, false}, // and just tried
		{.Failed, src, same, false, false, now - 60, false, false},
		{.Failed, src, same, false, false, now - MODEL_RETRY_SECS, false, true},
		{.Signed_Out, src, same, false, false, now - MODEL_RETRY_SECS, false, true},
		{.Ok, src, same, true, false, 0, false, true},                                      // Codex has a newer list
		{.Ok, {now - 60, 0, 0}, same, false, false, 0, false, true},                        // an older Diri's cache
		{.Ok, {now + 900, 11, 22}, same, false, false, 0, false, true},                     // the clock went back
	}) {
		switched, ask := models_due(c.status, c.src, c.look, c.newer, c.force, now, c.tried)
		testing.expectf(t, switched == c.switched && ask == c.ask, "case %d: %v %v", i, switched, ask)
	}
}

@(test)
test_models_answer_replaces_only_its_provider :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	al := context.temp_allocator
	look := Model_Look{account = 1, cli = 2}
	b := new(Model_Bank, al)
	b = models_bank_answered(b, .Claude, look, .Ok, mr_entries(.Claude, "claude", 3), true, 1000, al)
	b = models_bank_answered(b, .Codex, look, .Ok, mr_entries(.Codex, "gpt", 12), true, 2000, al)
	testing.expect_value(t, mr_listed(b, .Claude), 3)
	testing.expect_value(t, mr_listed(b, .Codex), 12)
	testing.expect_value(t, b.fetched_at, 1000)

	// Timed out: the earlier list stays, and stays as old as it was.
	late := models_bank_answered(b, .Codex, look, .Failed, nil, true, 9000, al)
	testing.expect_value(t, late.status[.Codex], Model_Provider_Status.Ok)
	testing.expect_value(t, mr_listed(late, .Codex), 12)
	testing.expect_value(t, late.src[.Codex].fetched_at, 2000)

	// Signed out: nothing to pick, the names stay.
	out := models_bank_answered(b, .Codex, look, .Signed_Out, nil, true, 9000, al)
	testing.expect_value(t, out.status[.Codex], Model_Provider_Status.Signed_Out)
	testing.expect_value(t, mr_listed(out, .Codex), 0)
	testing.expect_value(t, out.count, 15)
	testing.expect_value(t, model_provider_note(.Codex, .Signed_Out), "Not signed in")

	// In a picker, that note is the way in; a timeout's is only a note.
	prev := models_bank_published()
	models_bank_publish(out)
	testing.expect_value(t, model_row_note(.Codex), "Sign in to Codex")
	testing.expect(t, picker_selectable({kind = .Note, prov = .Codex}))
	models_bank_publish(model_bank_with(out, .Codex, nil, .Failed, {}, al))
	testing.expect(t, !picker_selectable({kind = .Note, prov = .Codex}))
	models_bank_publish(prev)

	// Timed out as someone else: never the first account's list.
	other := models_bank_switched(b, .Codex, 5, nil, al)
	testing.expect_value(t, other.status[.Codex], Model_Provider_Status.Unknown)
	testing.expect_value(t, mr_listed(other, .Codex), 0)
	other = models_bank_answered(other, .Codex, {account = 5, cli = 2}, .Failed, nil, true, 9000, al)
	testing.expect_value(t, other.status[.Codex], Model_Provider_Status.Failed)
	testing.expect_value(t, mr_listed(other, .Codex), 0)
	testing.expect_value(t, mr_listed(other, .Claude), 3)
	testing.expect_value(t, model_provider_note(.Codex, .Failed), "Couldn’t load models")

	// From Codex's file: shown, and due again at the next retry.
	file := models_bank_answered(b, .Codex, look, .Ok, mr_entries(.Codex, "gpt", 2), false, 9000, al)
	_, ask := models_due(.Ok, file.src[.Codex], look, false, false, 9000 + MODEL_RETRY_SECS, 9000)
	testing.expect(t, ask)
}

// Two spaces on two Claude accounts: each shows its own models, at once after the first time.
@(test)
test_models_follow_the_chats_account :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	al := context.temp_allocator
	prev := models_bank_published()
	defer models_bank_publish(prev)
	A, B := Model_Look{account = 1, cli = 2}, Model_Look{account = 5, cli = 2}
	now := i64(1_000_000)
	models_follow(.Claude, "a", now)
	b := models_bank_answered(new(Model_Bank, al), .Codex, {account = 9, cli = 9}, .Ok, mr_entries(.Codex, "gpt", 2), true, now, al)
	a := models_bank_answered(b, .Claude, A, .Ok, mr_entries(.Claude, "max", 3), true, now, al)
	models_bank_publish(a)

	// Never asked before: what was there stays until its own list is, and isn't taken for its own.
	models_follow(.Claude, "b", now)
	testing.expect_value(t, models_bank(), a)
	stand := models_bank_switched(a, .Claude, B.account, nil, al)
	testing.expect_value(t, stand.status[.Claude], Model_Provider_Status.Ok)
	testing.expect_value(t, mr_listed(stand, .Claude), 3)
	_, ask := models_due(.Ok, stand.src[.Claude], B, false, false, now, 0)
	testing.expect(t, ask)
	failed := models_bank_answered(stand, .Claude, B, .Failed, nil, true, now, al)
	testing.expect_value(t, failed.status[.Claude], Model_Provider_Status.Failed)
	testing.expect_value(t, mr_listed(failed, .Claude), 0)
	out := models_bank_answered(stand, .Claude, B, .Signed_Out, nil, true, now, al)
	testing.expect_value(t, out.status[.Claude], Model_Provider_Status.Signed_Out)

	// Its own: only its models to pick, the other's known by name for a chat beside it.
	own := models_bank_answered(stand, .Claude, B, .Ok, mr_entries(.Claude, "pro", 2), true, now, al)
	testing.expect_value(t, mr_listed(own, .Claude), 2)
	testing.expect_value(t, own.count, 2 + 2 + 3)
	models_bank_publish(own)

	// Back and forth: right away, and from the second time on not a new bank each time.
	models_follow(.Claude, "a", now)
	back := models_bank()
	testing.expect(t, back.src[.Claude].account == 1 && mr_listed(back, .Claude) == 3 && mr_listed(back, .Codex) == 2)
	models_follow(.Claude, "b", now)
	testing.expect_value(t, models_bank(), own)
	models_follow(.Claude, "a", now)
	testing.expect_value(t, models_bank(), back)

	// A newer Codex list is not undone by going back.
	models_bank_publish(models_bank_answered(back, .Codex, {account = 9, cli = 9}, .Ok, mr_entries(.Codex, "gpt", 4), true, now + 9, al))
	models_follow(.Claude, "b", now)
	testing.expect(t, mr_listed(models_bank(), .Codex) == 4 && mr_listed(models_bank(), .Claude) == 2)

	// A stand-in is not remembered as the account's.
	models_follow(.Claude, "c", now)
	models_bank_publish(models_bank_switched(models_bank(), .Claude, 7, nil, al))
	models_follow(.Claude, "b", now)
	models_follow(.Claude, "c", now)
	testing.expect_value(t, models_bank().src[.Claude].account, u64(5)) // b's, until c is looked at again

	// Codex follows by itself: its list changes and Claude's doesn't.
	models_follow(.Claude, "b", now)
	models_follow(.Codex, "x", now)
	models_bank_publish(models_bank_answered(models_bank(), .Codex, {account = 20, cli = 9}, .Ok, mr_entries(.Codex, "gpt", 3), true, now, al))
	models_follow(.Codex, "", now)
	testing.expect(t, mr_listed(models_bank(), .Codex) == 4 && mr_listed(models_bank(), .Claude) == 2)
	models_follow(.Codex, "x", now)
	testing.expect(t, mr_listed(models_bank(), .Codex) == 3 && mr_listed(models_bank(), .Claude) == 2)
	models_follow(.Codex, "", now)
}

@(test)
test_models_cache_keeps_sources :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	al := context.temp_allocator
	b := models_bank_answered(new(Model_Bank, al), .Claude, {account = 0xfedcba9876543210, cli = 3}, .Ok, mr_entries(.Claude, "claude", 2), true, 1000, al)
	b = models_bank_answered(b, .Gemini, {account = 4, cli = 5}, .Signed_Out, nil, true, 3000, al)
	b2, ok := models_cache_decode(models_cache_encode(b, al), al)
	testing.expect(t, ok)
	testing.expect_value(t, b2.src[.Claude], b.src[.Claude])
	testing.expect_value(t, b2.src[.Gemini], b.src[.Gemini])
	testing.expect_value(t, b2.status[.Gemini], Model_Provider_Status.Signed_Out)
	// A file from before this: dated by the whole file, no account known.
	old, ok2 := models_cache_decode(`{"version":2,"fetched_at":1234,"providers":{"claude":{"status":"ok","models":[{"id":"m","listed":true}]}}}`, al)
	testing.expect(t, ok2)
	testing.expect_value(t, old.src[.Claude], Model_Source{1234, 0, 0})
}

@(test)
test_models_parse_codex_appserver :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	es := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	listed, signed_out := models_parse_codex_appserver(CODEX_FIXTURE_LIVE, &es, context.temp_allocator)
	testing.expect(t, listed && !signed_out)
	testing.expect_value(t, len(es), 2)
	testing.expect(t, es[0].listed && es[0].label == "GPT-6.3-Astra" && es[0].efforts == Effort_Set{.Low, .XHigh})
	testing.expect(t, !es[1].listed)
	_, signed_out = models_parse_codex_appserver(CODEX_FIXTURE_SIGNED_OUT, &es, context.temp_allocator)
	testing.expect(t, signed_out)

	testing.expect(t, models_claude_signed_out(CLAUDE_FIXTURE_SIGNED_OUT))
	testing.expect(t, !models_claude_signed_out(MODEL_FIXTURE_CLAUDE_INIT)) // says nothing about an account
	signed_in, _ := strings.replace_all(CLAUDE_FIXTURE_SIGNED_OUT, `"tokenSource":"none"`, `"email":"a@example.com","tokenSource":"claude.ai"`, context.temp_allocator)
	testing.expect(t, !models_claude_signed_out(signed_in))
	cloud, _ := strings.replace_all(CLAUDE_FIXTURE_SIGNED_OUT, "firstParty", "bedrock", context.temp_allocator)
	testing.expect(t, !models_claude_signed_out(cloud))
}

@(test)
test_models_claude_login_reads_only_the_record :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, models_claude_login(`{"projects":{"a":{"prompt":"say \"oauthAccount\": {"}},"oauthAccount": {"accountUuid":"u","emailAddress":"a}@b.c","organizationUuid":"o","x":{"y":1}},"z":1}`), "|u|o|a}@b.c")
	testing.expect_value(t, models_claude_login(`{"projects":{}}`), "|signed out")
	testing.expect_value(t, models_claude_login(`{"oauthAccount":{"accountUuid":"u"`), "|signed out")
	testing.expect_value(t, models_claude_login(""), "|signed out")
}

when ODIN_OS != .Windows {
	// The real probes against stand-in CLIs, in a home of their own.
	@(test)
	test_models_probe_stand_in_clis :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		saved_home := test_home_save()
		defer test_home_restore(saved_home)
		home := fmt.aprintf("%s/../build/test-homes/model-refresh-%d", #directory, os.get_pid())
		wl_remove_tree(home)
		for d in ([?]string{".diri-odin", "bin", "pkg/bin", ".codex"}) do _ = os.make_directory_all(fmt.tprintf("%s/%s", home, d))
		defer {wl_remove_tree(home); delete(home)}
		os.set_env("HOME", home)
		data := fmt.aprintf("%s/.diri-odin", home)
		prev_data := g_test_data_dir
		g_test_data_dir = data
		defer {g_test_data_dir = prev_data; delete(data)}
		prev_home, prev_own, prev_use, prev_sh, prev_nosys := g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir
		defer g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir = prev_home, prev_own, prev_use, prev_sh, prev_nosys
		g_shell_env_test_home, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir = home, true, "", true
		g_shell_env_test_own_path = fmt.tprintf("%s/bin:/usr/bin:/bin", home)
		exec :: proc(path, body: string) {
			_ = os.write_entire_file(path, body)
			_ = os.chmod(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
		}
		file :: proc(home, name, body: string) {_ = os.write_entire_file(fmt.tprintf("%s/%s", home, name), body)}
		ask :: proc(p: Agent_Provider, look := Model_Look{}, same := true) -> (Model_Provider_Status, bool, int) {
			out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
			st, live := models_probe(p, look, same, &out)
			return st, live, len(out)
		}
		claude, codex, agy := fmt.tprintf("%s/bin/claude", home), fmt.tprintf("%s/bin/codex", home), fmt.tprintf("%s/bin/agy", home)

		// Not installed.
		for p in ([3]Agent_Provider{.Claude, .Codex, .Gemini}) {
			st, _, _ := ask(p)
			testing.expect_value(t, st, Model_Provider_Status.Unavailable)
		}

		// Signed out, broken, and the active account's login reaching the CLI.
		exec(claude, fmt.tprintf("#!/bin/sh\nread -r _\ncat <<'EOF'\n%sEOF\n", CLAUDE_FIXTURE_SIGNED_OUT))
		st, _, n := ask(.Claude)
		testing.expect_value(t, st, Model_Provider_Status.Signed_Out)
		exec(claude, "#!/bin/sh\nexit 1\n")
		st, _, _ = ask(.Claude)
		testing.expect_value(t, st, Model_Provider_Status.Failed)
		exec(claude, fmt.tprintf("#!/bin/sh\nread -r _\ncase \"$CLAUDE_SECURESTORAGE_CONFIG_DIR\" in */logins/claude/claude-2) ;; *) exit 3;; esac\ncat <<'EOF'\n%sEOF\n", MODEL_FIXTURE_CLAUDE_INIT))
		st, _, _ = ask(.Claude)
		testing.expect_value(t, st, Model_Provider_Status.Failed)
		file(data, "accounts.json", `{"active":{"claude":"claude-default"},"accounts":[{"id":"claude-default","agent":"claude","name":"a","builtin":true},{"id":"claude-2","agent":"claude","name":"b"}]}`)
		st, _, _ = ask(.Claude, {id = "claude-2"})
		testing.expect_value(t, st, Model_Provider_Status.Ok)
		st, _, _ = ask(.Claude, {id = "claude-9"}) // gone: never asked as someone else
		testing.expect_value(t, st, Model_Provider_Status.Failed)

		exec(agy, "#!/bin/sh\necho 'Error: Please sign in to view available models.' >&2\nexit 1\n")
		st, _, _ = ask(.Gemini)
		testing.expect_value(t, st, Model_Provider_Status.Signed_Out)
		exec(agy, "#!/bin/sh\necho 'Error: network unreachable' >&2\nexit 1\n")
		st, _, _ = ask(.Gemini)
		testing.expect_value(t, st, Model_Provider_Status.Failed)
		exec(agy, fmt.tprintf("#!/bin/sh\necho warning >&2\ncat <<'EOF'\n%sEOF\n", MODEL_FIXTURE_AGY_MODELS))
		st, _, _ = ask(.Gemini)
		testing.expect_value(t, st, Model_Provider_Status.Ok)

		// Codex answers itself; its file stands in when it can't, unless that may be another account's.
		live: bool
		exec(codex, fmt.tprintf("#!/bin/sh\n[ \"$1\" = app-server ] || exit 2\nread -r _\ncat <<'EOF'\n%sEOF\ncat >/dev/null\n", CODEX_FIXTURE_LIVE))
		file(home, ".codex/models_cache.json", EFFORT_FIXTURE_CODEX_CACHE)
		st, live, n = ask(.Codex)
		testing.expect(t, st == .Ok && live && n == 2)
		exec(codex, "#!/bin/sh\nexit 1\n")
		st, live, _ = ask(.Codex)
		testing.expect(t, st == .Ok && !live)
		st, _, _ = ask(.Codex, same = false)
		testing.expect_value(t, st, Model_Provider_Status.Failed)
		// model/list refused: Codex's file, at once, and its defaults with it.
		exec(codex, "#!/bin/sh\nread -r _\ncat <<'EOF'\n{\"id\":1,\"result\":{}}\n{\"id\":3,\"error\":{\"code\":-32603,\"message\":\"failed to load models\"}}\n{\"id\":2,\"result\":{\"account\":{\"type\":\"chatgpt\"},\"requiresOpenaiAuth\":true}}\nEOF\ncat >/dev/null\n")
		started := time.tick_now()
		{
			out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
			st, live = models_probe(.Codex, {}, true, &out)
			testing.expect(t, st == .Ok && !live && len(out) == 2)
			if len(out) == 2 do testing.expect_value(t, out[0].cli_effort, Effort_Level.Medium)
		}
		testing.expect(t, time.duration_seconds(time.tick_since(started)) < 10, "an answered error does not wait for the timeout")
		// The live answer gives the same defaults, and Diri asks for hidden models too.
		exec(codex, fmt.tprintf("#!/bin/sh\n[ \"$1\" = app-server ] || exit 2\ncat <<'EOF'\n%sEOF\ncat > '%s/codex-stdin.txt'\n", MODEL_FIXTURE_CODEX_MODEL_LIST, home))
		{
			out := make([dynamic]Model_Entry, 0, 8, context.temp_allocator)
			st, live = models_probe(.Codex, {}, true, &out)
			testing.expect(t, st == .Ok && live && len(out) == 6)
			if len(out) == 6 do testing.expect_value(t, out[0].cli_effort, Effort_Level.Medium)
			sent, _ := os.read_entire_file(fmt.tprintf("%s/codex-stdin.txt", home), context.temp_allocator)
			testing.expect(t, strings.contains(string(sent), `"method":"model/list","params":{"limit":500,"includeHidden":true}`), string(sent))
			testing.expect(t, strings.index(string(sent), `"method":"initialized"`) < strings.index(string(sent), `"method":"model/list"`), "initialized before model/list")
		}
		exec(codex, fmt.tprintf("#!/bin/sh\nread -r _\ncat <<'EOF'\n%sEOF\ncat >/dev/null\n", CODEX_FIXTURE_SIGNED_OUT))
		st, _, _ = ask(.Codex)
		testing.expect_value(t, st, Model_Provider_Status.Signed_Out)

		// A login changes the account, and nothing else does.
		key :: proc(p: Agent_Provider) -> u64 {return models_account_key(p)}
		none := key(.Claude)
		file(home, ".claude.json", `{"numStartups":1,"oauthAccount":{"accountUuid":"u1","emailAddress":"a@example.com"}}`)
		first := key(.Claude)
		file(home, ".claude.json", `{"numStartups":2,"oauthAccount":{"accountUuid":"u1","emailAddress":"a@example.com"}}`)
		testing.expect(t, none != first && key(.Claude) == first)
		file(home, ".claude.json", `{"numStartups":2,"oauthAccount":{"accountUuid":"u2","emailAddress":"b@example.com"}}`)
		testing.expect(t, key(.Claude) != first)
		lists := fmt.tprintf("%s/model-lists", data)
		file(data, "accounts.json", `{"active":{"claude":"claude-2"},"accounts":[{"id":"claude-2","agent":"claude","name":"c"}]}`)
		slot_key := models_account_key(.Claude)
		testing.expect(t, slot_key != first)
		// The chat's own account goes before the one in use for everything; one that is gone doesn't.
		file(data, "accounts.json", `{"active":{"claude":"claude-2"},"accounts":[{"id":"claude-2","agent":"claude","name":"c"},{"id":"claude-3","agent":"claude","name":"d"}]}`)
		third := models_account_key(.Claude, "claude-3")
		testing.expect(t, third != slot_key)
		gone := models_account_key(.Claude, "claude-9")
		testing.expect_value(t, gone, slot_key)
		codex_out := key(.Codex)
		file(home, ".codex/auth.json", `{"tokens":{"account_id":"acct-1","access_token":"one"}}`)
		codex_in := key(.Codex)
		file(home, ".codex/auth.json", `{"tokens":{"account_id":"acct-1","access_token":"two"}}`)
		testing.expect(t, codex_out != codex_in && key(.Codex) == codex_in) // a refreshed token is the same account

		// npm: a link to a script that looks the same in every version.
		exec(fmt.tprintf("%s/pkg/bin/tool.js", home), "#!/bin/sh\n")
		file(home, "pkg/package.json", `{"version":"1.0.0"}`)
		_ = os.symlink(fmt.tprintf("%s/pkg/bin/tool.js", home), fmt.tprintf("%s/bin/tool", home))
		one := models_cli_key(fmt.tprintf("%s/bin/tool", home))
		testing.expect(t, one != 0 && models_cli_key(fmt.tprintf("%s/bin/tool", home)) == one)
		file(home, "pkg/package.json", `{"version":"1.0.1"}`)
		testing.expect(t, models_cli_key(fmt.tprintf("%s/bin/tool", home)) != one)

		// Lists of other accounts come back, and don't pile up.
		al := context.temp_allocator
		for i in 1 ..= MODEL_LISTS_KEPT + 3 {
			b := models_bank_answered(new(Model_Bank, al), .Codex, {account = u64(i), cli = 1}, .Ok, mr_entries(.Codex, fmt.tprintf("m%d", i), 2), true, 1000, al)
			models_list_keep(b, .Codex)
			time.sleep(2 * time.Millisecond)
		}
		files, _ := os.read_all_directory_by_path(lists, al)
		testing.expect_value(t, len(files), MODEL_LISTS_KEPT)
		testing.expect(t, models_list_kept(.Codex, 1) == nil)
		last := models_list_kept(.Codex, u64(MODEL_LISTS_KEPT + 3))
		testing.expect(t, last != nil && last.specs[0].id == "m11-0")
		if last != nil {
			sw := models_bank_switched(new(Model_Bank, al), .Codex, last.src[.Codex].account, last, al)
			testing.expect(t, sw.status[.Codex] == .Ok && sw.listed == 2)
		}
	}
}

// The two dropdowns that list models (Settings > Agents, Events) scroll to the last one. With
// DIRI_MODEL_MENUS_PNG set they are also drawn to that folder.
@(test)
test_model_dropdowns_reach_every_model :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	prev := models_bank_published()
	defer models_bank_publish(prev)
	al := context.temp_allocator
	claude := mr_entries(.Claude, "claude-model", 4)
	for &e in claude do e.efforts = {.Low, .High}
	b := models_bank_answered(new(Model_Bank, al), .Claude, {}, .Ok, claude, true, 1, al)
	models_bank_publish(models_bank_answered(b, .Codex, {}, .Ok, mr_entries(.Codex, "codex-model", 60), true, 1, al))

	png := os.get_env("DIRI_MODEL_MENUS_PNG", al)
	if len(png) > 0 do _ = os.make_directory_all(png)
	W, H :: f32(760), f32(560)
	th := theme_build(.Neutral, true, false)
	dl: Draw_List
	begin :: proc(dl: ^Draw_List, th: ^Theme) {
		cap: i32
		quads := diri_os_headless_quad_buf(&cap)
		dl^ = Draw_List{quads = quads, cap = cap}
		draw_rect(dl, {0, 0, W, H}, th.surfaces[0], 0)
	}
	shot :: proc(dl: ^Draw_List, th: ^Theme, dir, name: string) {
		if len(dir) == 0 do return
		bg := th.surfaces[0]
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), dl.count, W, H, &bg[0])
	}

	// Settings > Agents, Codex's model.
	app := &g_app
	_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	saved_tab, saved_sub := app.settings_tab, g_set_gen.sub
	app.settings_tab, g_set_gen.sub = .General, .Agents
	defer {
		app.settings_tab, g_set_gen.sub = saved_tab, saved_sub
		behavior_dismiss_top(&app.beh)
		g_adui = {focus_slot = -1}
		agent_defaults_reset_test()
	}
	vp := Rect{0, 0, W, H}
	page :: proc(dl: ^Draw_List, vp: Rect, th: ^Theme, mx, my: f32) {
		begin(dl, th)
		_ = agent_defaults_settings_draw(dl, &g_app, 24, 20, W - 48, vp, th, mx, my, true)
	}
	page(&dl, vp, &th, -1, -1)
	r := g_adui.model_r[1]
	testing.expect(t, agent_defaults_settings_click(app, r.x + 4, r.y + 4))
	page(&dl, vp, &th, -1, -1)
	m := g_adui.menu_r
	testing.expect_value(t, g_adui.opt_n, 61)
	testing.expect(t, m.y >= vp.y && m.y + m.h <= vp.y + vp.h, "the menu stays on the page")
	shot(&dl, &th, png, "agents-top")
	testing.expect(t, agent_defaults_settings_wheel(app, m.x + 20, m.y + 20, -9999))
	page(&dl, vp, &th, m.x + 20, m.y + m.h - 20)
	shot(&dl, &th, png, "agents-end")
	testing.expect(t, agent_defaults_settings_click(app, m.x + 20, m.y + m.h - 20))
	testing.expect_value(t, agent_defaults_model(.Codex, al), "codex-model-59")
	// Opened again, it starts at the chosen one.
	_ = agent_defaults_settings_click(app, r.x + 4, r.y + 4)
	page(&dl, vp, &th, -1, -1)
	last := g_adui.opt_r[60]
	testing.expect(t, last.y + last.h <= g_adui.menu_r.y + g_adui.menu_r.h)
	// A short list is as it was: whole, below its button.
	_ = agent_defaults_settings_click(app, -1, -1)
	e := g_adui.effort_r[0]
	_ = agent_defaults_settings_click(app, e.x + 4, e.y + 4)
	page(&dl, vp, &th, -1, -1)
	testing.expect_value(t, g_adui.menu_r.y, e.y + e.h + 4)
	testing.expect_value(t, g_adui.menu_r.h, g_adui.menu_full_h)

	// Events, a new source's model.
	ev := &app.events_view
	saved_list := ev.list_vp_r
	saved_flow := new_clone(ev.flow) // large: next to another value in one assignment it takes the compiler 8 GB
	defer {ev.flow = saved_flow^; free(saved_flow); ev.list_vp_r = saved_list; ev.menu = {}}
	events_flow_open(&ev.flow, .Webhook, &app.client)
	ev.list_vp_r = {16, 60, W - 32, H - 76}
	ev.flow.model_r = {200, 300, 220, 30}
	testing.expect(t, events_flow_handle_click(ev, &app.client, 210, 310, vp))
	testing.expect_value(t, ev.menu.count, 64)
	testing.expect(t, ev.menu.r.y >= 0 && ev.menu.r.y + ev.menu.r.h <= H)
	mr := ev.menu.r
	testing.expect(t, events_view_handle_scroll(ev, mr.x + 20, mr.y + 20, -9999))
	begin(&dl, &th)
	_ = events_draw_menu(&dl, ev, &app.client.events, &th, mr.x + 20, mr.y + mr.h - 20, true)
	shot(&dl, &th, png, "events-end")
	testing.expect(t, events_view_handle_click(ev, &app.client, mr.x + 20, mr.y + mr.h - 20))
	testing.expect_value(t, string(ev.flow.model[:ev.flow.model_n]), "codex-model-59")
}

// Going back and forth between spaces that differ in several agents makes no new catalogs: they are never freed.
@(test)
test_models_switching_spaces_keeps_to_few_banks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	prev := models_bank_published()
	defer models_bank_publish(prev)
	now := i64(1_000_000)
	al := context.temp_allocator
	// Three spaces, each with accounts of its own for four agents and models no other has.
	for i in 1 ..= 3 do for p in MODEL_CLI_PROVIDERS {
		models_follow(p, fmt.tprintf("few-%d-%d", int(p), i), now)
		models_bank_publish(models_bank_answered(models_bank(), p, {account = u64(i), cli = 1}, .Ok, mr_entries(p, fmt.tprintf("%s-%d", provider_name(p), i), 4 + i), true, now, al))
	}
	seen := make(map[^Model_Bank]bool, al)
	after := 0
	for k in 0 ..< 300 {
		i := (k * k + k / 3) % 3 + 1 // in no fixed order
		for p in MODEL_CLI_PROVIDERS {
			models_follow(p, fmt.tprintf("few-%d-%d", int(p), i), now)
			seen[models_bank()] = true
		}
		b := models_bank()
		for p in MODEL_CLI_PROVIDERS do testing.expectf(t, b.src[p].account == u64(i) && mr_listed(b, p) == 4 + i, "%d: %v", k, p)
		if k == 99 do after = len(seen)
	}
	testing.expectf(t, len(seen) == after, "%d banks after 100 switches, %d after 300", after, len(seen))
	testing.expectf(t, len(seen) < 64, "%d", len(seen))
}

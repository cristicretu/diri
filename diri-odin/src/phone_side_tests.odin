package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Side chats asked from the phone (phone_side.odin): what is kept, and what a newer daemon gets.
// The asking itself, with an agent, is scripts/phone_e2e.py's `side`; forks, retry and edit `branch`.
@(test)
test_phone_side_chat_kept_and_carried_over :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	defer free_all(context.temp_allocator)
	phone_sides_reset()
	defer phone_sides_reset()
	d: Daemon
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-side"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("s"), last_provider = .Claude})
	json_of :: proc(d: ^Daemon) -> string {
		sb := strings.builder_make(context.temp_allocator)
		phone_side_json(&sb, d, "t-side")
		return strings.to_string(sb)
	}
	adopt :: proc(s: string) {
		v, err := json.parse_string(s, parse_integers = true, allocator = context.temp_allocator)
		if err == nil do phone_side_handoff_adopt(v.(json.Object))
	}

	testing.expect_value(t, phone_side_version("t-side"), 0)
	testing.expect(t, strings.contains(json_of(&d), `"items":[]`))
	adopt(`{"sides":[{"chat":"t-side","model":"claude-opus-5-5","efforts":"claude-opus-5-5\tlow\n","items":[
		{"id":"q-1","quote":"the \"quote\"","question":"why?","answer":"because"},{"id":"q-2","question":"and?","agent":"codex"}]},{"chat":""},7]}`)
	v := phone_side_version("t-side")
	testing.expect(t, v > 0)
	s := json_of(&d)
	testing.expect(t, strings.contains(s, `{"id":"q-1","quote":"the \"quote\"","question":"why?","agent":"claude","answer":"because","state":"done"}`), s)
	testing.expect(t, strings.contains(s, `{"id":"q-2","question":"and?","agent":"codex","error":"Codex couldn't answer.","state":"failed"}`), "nothing is left waiting for a daemon that is gone")

	// Written and read again it is the same.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ledger":[]`)
	phone_side_handoff_write(&sb)
	strings.write_byte(&sb, '}')
	phone_sides_reset()
	adopt(strings.to_string(sb))
	after := json_of(&d)
	testing.expect_value(t, after[strings.index(after, `"model"`):], s[strings.index(s, `"model"`):])
	testing.expect(t, phone_side_version("t-side") > v, "and the phone hears it again")

	// An answer for the Mac's own side chat, or one that has ended, changes nothing here.
	v = phone_side_version("t-side")
	phone_side_take("t-side", "q-1", "other", "")
	phone_side_take("t-side", "mac-1", "other", "")
	phone_side_take("t-else", "q-1", "other", "")
	testing.expect_value(t, phone_side_version("t-side"), v)

	// Not without end: the oldest side chat goes.
	for i in 0 ..< PHONE_SIDES_MAX do adopt(fmt.tprintf(`{{"sides":[{{"chat":"t-%d","items":[]}}]}}`, i))
	testing.expect_value(t, phone_side_version("t-side"), 0)
}

// The side chat's model and level are its own: the chat it is beside keeps its.
@(test)
test_phone_side_chat_picks_its_model :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	dir, derr := os.make_directory_temp("", "diri-pside-*", context.temp_allocator)
	if !testing.expect(t, derr == nil) do return
	g_phone_data_dir = dir
	phone_sides_reset()
	defer {
		phone_sides_reset()
		phone_files_reset()
		g_phone_data_dir = ""
		os.remove_all(dir)
	}
	prev := models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Opus 5.5", provider = .Claude, listed = true, efforts = {.Low, .High}, default_effort = .High})
	append(&per[.Claude], Model_Entry{id = "claude-sonnet-5", label = "Sonnet 5", provider = .Claude, listed = true, efforts = {.Low, .High}, default_effort = .High})
	append(&per[.Acp], Model_Entry{id = "acp:opencode", label = "OpenCode", provider = .Acp, listed = true})
	status: [Agent_Provider]Model_Provider_Status
	bank := model_bank_build(&per, status, 1, context.temp_allocator)
	models_bank_publish(bank)
	sync.atomic_store(&g_model_bank_threads, bank)
	defer {
		models_bank_publish(prev)
		sync.atomic_store(&g_model_bank_threads, nil)
	}
	d: Daemon
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-pick"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("s"), last_provider = .Claude})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-new"), model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-host"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("s"), last_provider = .Claude, host = strings.clone("box")})
	pump := test_pump_start(&d)
	defer test_pump_stop(pump)
	pick :: proc(t: ^testing.T, id, body: string, want: int, loc := #caller_location) -> string {
		res := phone_test_dispatch("POST", fmt.tprintf("/api/session/%s/side/model", id), body)
		defer delete(res.body)
		testing.expect_value(t, res.status, want, loc = loc)
		return strings.clone(string(res.body[:]), context.temp_allocator)
	}

	s := pick(t, "t-pick", `{"model":"claude-sonnet-5","effort":"low"}`, 200)
	testing.expect(t, strings.contains(s, `"model":{"id":"claude-sonnet-5","label":"Sonnet 5","provider":"claude","effort":"low"}`), s)
	s = pick(t, "t-pick", `{"effort":"default"}`, 200)
	testing.expect(t, strings.contains(s, `"id":"claude-sonnet-5"`) && !strings.contains(s, `"effort"`), s)
	th := &d.state.threads[0]
	testing.expect(t, th.model_id == "claude-opus-5-5" && len(th.efforts) == 0, "the chat's own stay")
	_ = pick(t, "t-pick", `{"model":"acp:opencode"}`, 400)
	_ = pick(t, "t-pick", `{"model":"--resume"}`, 400)
	_ = pick(t, "t-pick", `{"effort":"bogus"}`, 400)
	_ = pick(t, "t-pick", `{"speed":"warp"}`, 400)
	_ = pick(t, "t-new", `{"model":"claude-sonnet-5"}`, 409) // nothing to ask about yet
	_ = pick(t, "t-host", `{"model":"claude-sonnet-5"}`, 409) // as on the Mac
}

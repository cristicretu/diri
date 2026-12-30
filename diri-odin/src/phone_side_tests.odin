package diri

import "core:encoding/json"
import "core:fmt"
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
		{"id":"q-1","quote":"the \"quote\"","question":"why?","answer":"because"},{"id":"q-2","question":"and?"}]},{"chat":""},7]}`)
	v := phone_side_version("t-side")
	testing.expect(t, v > 0)
	s := json_of(&d)
	testing.expect(t, strings.contains(s, `{"id":"q-1","quote":"the \"quote\"","question":"why?","answer":"because","state":"done"}`), s)
	testing.expect(t, strings.contains(s, `{"id":"q-2","question":"and?","error":"Claude couldn't answer.","state":"failed"}`), "nothing is left waiting for a daemon that is gone")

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

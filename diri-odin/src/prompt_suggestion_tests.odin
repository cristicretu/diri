package diri

import "core:encoding/json"
import "core:strings"
import "core:testing"

// Settings › General › Agents › Suggest next message: what is stored, and what each switch gates.

@(private = "file")
ps_parse :: proc(t: ^testing.T, js: string, out: ^Store_State) -> bool {
	store_state_init(out)
	return testing.expect(t, store_state_parse_json(transmute([]u8)js, out), "parse state JSON")
}

@(test)
test_prompt_suggestion_prefs_defaults_and_old_files :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A fresh state: Claude off (each suggestion is an extra request), Codex on, as before.
	fresh: Store_State
	store_state_init(&fresh)
	defer store_state_destroy(&fresh)
	testing.expect(t, !prompt_suggestion_provider_on(&fresh.prefs, .Claude))
	testing.expect(t, prompt_suggestion_provider_on(&fresh.prefs, .Codex))
	testing.expect(t, prompt_suggestion_provider_on(&fresh.prefs, .Gemini))
	testing.expect(t, prompt_suggestion_provider_on(&fresh.prefs, .Acp))

	// A file written before the switches: no keys, or Claude's opt-in alone.
	none: Store_State
	defer store_state_destroy(&none)
	if !ps_parse(t, `{"version":1,"prefs":{"onboarding_completed":true},"groups":[],"threads":[]}`, &none) do return
	testing.expect(t, !none.prefs.prompt_suggestions && !none.prefs.codex_suggestions_off)
	opted: Store_State
	defer store_state_destroy(&opted)
	if !ps_parse(t, `{"version":1,"prefs":{"prompt_suggestions":true},"groups":[],"threads":[]}`, &opted) do return
	testing.expect(t, opted.prefs.prompt_suggestions && !opted.prefs.codex_suggestions_off)

	// Both keys are always written, so turning one off reaches the daemon; and they round-trip.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &fresh, false)
	js := strings.to_string(sb)
	testing.expect(t, strings.contains(js, `"prompt_suggestions":false`), js)
	testing.expect(t, strings.contains(js, `"codex_suggestions_off":false`), js)
	fresh.prefs.prompt_suggestions = true
	fresh.prefs.codex_suggestions_off = true
	strings.builder_reset(&sb)
	store_state_write_json(&sb, &fresh, false)
	back: Store_State
	defer store_state_destroy(&back)
	if !ps_parse(t, strings.to_string(sb), &back) do return
	testing.expect(t, back.prefs.prompt_suggestions && back.prefs.codex_suggestions_off)

	// A client that says nothing about them (an older build) leaves them as they are.
	p := back.prefs
	store_prefs_from_json(json_test_obj(`{"dark_mode":true}`), &p)
	testing.expect(t, p.prompt_suggestions && p.codex_suggestions_off)
	store_prefs_from_json(json_test_obj(`{"prompt_suggestions":false,"codex_suggestions_off":false}`), &p)
	testing.expect(t, !p.prompt_suggestions && !p.codex_suggestions_off)
}

@(private = "file")
json_test_obj :: proc(s: string) -> json.Object {
	v, _ := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
	obj, _ := v.(json.Object)
	return obj
}

@(test)
test_prompt_suggestion_clear_for_agent :: proc(t: ^testing.T) {
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	append(&st.threads, Store_Thread{id = strings.clone("t-claude"), last_provider = .Claude, suggestion = strings.clone("Run the tests")})
	append(&st.threads, Store_Thread{id = strings.clone("t-codex"), last_provider = .Codex, suggestion = strings.clone("Ship it")})
	append(&st.threads, Store_Thread{id = strings.clone("t-new"), suggestion = strings.clone("Open the diff")})
	prompt_suggestion_clear_for(&st, .Codex)
	testing.expect_value(t, st.threads[0].suggestion, "Run the tests")
	testing.expect_value(t, st.threads[1].suggestion, "")
	testing.expect_value(t, st.threads[2].suggestion, "") // no known agent: cleared too
}

// Right in the empty composer takes the suggestion like Tab; nowhere else does it.
@(test)
test_prompt_suggestion_right_arrow :: proc(t: ^testing.T) {
	test_app_wide_lock() // g_cq, the selected model
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	th := Store_Thread{id = "t-sug"}
	defer delete(th.suggestion)
	reset :: proc(app: ^App_State, th: ^Store_Thread) {
		delete(th.suggestion)
		th.suggestion = strings.clone("Review the diff")
		app.composer_field = {}
		app.composer_field.sel_anchor = -1
		app.beh.focused_id = ID_COMPOSER_INPUT
		app.mention_popup.open = false
	}
	key :: proc(k: Key_Code, mods := u32(0)) -> Event {return Event{kind = .Key_Down, key = k, mods = mods}}

	reset(app, &th)
	testing.expect(t, prompt_suggestion_key(app, &th, key(.Right)), "Right takes it")
	testing.expect_value(t, field_str(&app.composer_field), "Review the diff")
	testing.expect_value(t, th.suggestion, "")
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right)), "then Right is the caret's again")

	reset(app, &th)
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right, MOD_SHIFT)), "Shift+Right selects")
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right, MOD_ALT)))
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right, MOD_CMD)))
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Left)))
	testing.expect_value(t, th.suggestion, "Review the diff")

	app.beh.focused_id = 0 // focus is elsewhere (a list, a pane): its arrow keys stay its own
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right)))
	testing.expect(t, prompt_suggestion_key(app, &th, key(.Tab)), "Tab still takes it from anywhere")
	testing.expect_value(t, field_str(&app.composer_field), "Review the diff")

	reset(app, &th)
	_ = field_append_text(&app.composer_field, "fix")
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right)), "with text, Right moves the caret")
	reset(app, &th)
	app.mention_popup.open = true
	testing.expect(t, !prompt_suggestion_key(app, &th, key(.Right)), "the mention list has the keys")

	reset(app, &th)
	testing.expect(t, prompt_suggestion_key(app, &th, key(.Escape)), "Esc dismisses")
	testing.expect_value(t, th.suggestion, "")
	testing.expect_value(t, app.composer_field.len, 0)
}

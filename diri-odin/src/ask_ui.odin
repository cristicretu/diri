package diri

// Card for a question the agent is waiting on (ask_user.odin), docked above the composer using the
// Fluid Functionalism AskUserQuestions (`qa9aa`) card: quiet caption + count + dismiss, the
// question, pill option rows with gliding Fluid_Hover and right-side 1–9 shortcuts that morph into
// a circular submit arrow on hover/focus. A single-select click picks and moves on after 200 ms;
// multi-select uses Continue / Submit (⌘↵). Text typed in the composer while the card is up is the
// free-text answer to the current question. Esc dismisses. Answered questions stay in the thread as
// compact rows under the reply that asked them (ask_answered_rows).
//
// Moving between questions takes the composer's text with the question it was typed for, and puts
// back what the next one has: text typed but not sent, else its typed answer (`shown`). That text is
// the card's, not a message: it leaves the composer with the card and never goes into the chat's
// draft (ask_ui_composer_leave). Text that was in the composer before the card came, or that was
// put there since (a queued message to edit, a stashed prompt), is left alone. Words typed for a
// question and never sent go back to the composer once the answers are sent (ask_ui_submit).
//
// Digits and Space reach the app only as Text events: every platform layer (platform_macos.m
// keyDown:, plat_linux.c key_press, plat_win32.c key_down) sends printable keys without a modifier
// as text, never as Key_Down. So the 1-9 shortcuts of every card in the stack are read from the
// text, before it would land in the composer (ask_ui_handle_text), and only while the composer is
// empty. One card owns the keys (ask_keys_owner); only that card shows its numbers.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

ASK_UI_ADVANCE_DELAY :: 0.2 // auto-advance after a single-select pick
ASK_UI_SAVED_MAX     :: 16

Ask_UI :: struct {
	key_buf:    [160]u8, // thread id + request id the state belongs to
	key_len:    int,
	q_index:    int,
	selected:   [ASK_MAX_QUESTIONS]u32, // option bitmask per question
	custom:     [ASK_MAX_QUESTIONS]string, // free-text answer per question (heap; exported inline refs)
	typed:      [ASK_MAX_QUESTIONS]string, // typed for a question not on screen, not sent (heap; exported inline refs)
	atts:       [ASK_MAX_QUESTIONS][dynamic]string, // committed attachments per question (heap)
	typed_atts: [ASK_MAX_QUESTIONS][dynamic]string, // unsent draft attachments per question (heap)
	shown:      string, // what the card put in the composer (heap); "" = nothing
	shown_atts: bool,   // true when the card placed attachments in the composer
	mine:       bool, // the composer's text/attachments are the card's: it was empty since the card came or other text was put in it
	restore:    bool, // the question's text/attachments are not in the composer: put them back once that is empty
	anim:       FF_Ask_Anim, // Fluid_Hover + submit arrow springs + keyboard highlight
	advance_at: f64, // elapsed_sec deadline of a pending auto-advance; 0 = none
	sent:       bool,
	hit:        FF_Ask_Hit, // last frame's hit rects
	room:       f32, // from the top of the chat to what the cards sit on, this frame (0 = not known)
}

Ask_UI_Saved :: struct {
	key:        string,
	q_index:    int,
	selected:   [ASK_MAX_QUESTIONS]u32,
	custom:     [ASK_MAX_QUESTIONS]string,
	typed:      [ASK_MAX_QUESTIONS]string,
	atts:       [ASK_MAX_QUESTIONS][dynamic]string,
	typed_atts: [ASK_MAX_QUESTIONS][dynamic]string,
	mine:       bool,
	restore:    bool,
}

ASK_UI_MAX_SHARE :: f32(0.6) // of the room above the composer: the rest shows what the question is about

g_ask_ui: Ask_UI
@(private = "file")
g_ask_saved: [dynamic]Ask_UI_Saved

@(private = "file")
ask_att_clear :: proc(dst: ^[dynamic]string) {
	h := runtime.heap_allocator()
	for p in dst do delete(p, h)
	clear(dst)
}

@(private = "file")
ask_att_destroy :: proc(dst: ^[dynamic]string) {
	h := runtime.heap_allocator()
	for p in dst do delete(p, h)
	delete(dst^)
	dst^ = nil
}

@(private = "file")
ask_att_replace :: proc(dst: ^[dynamic]string, src: []string) {
	ask_att_clear(dst)
	if len(src) == 0 do return
	h := runtime.heap_allocator()
	if dst^ == nil do dst^ = make([dynamic]string, 0, len(src), h)
	for p in src do if len(p) > 0 do append(dst, strings.clone(p, h))
}

@(private = "file")
ask_att_equal :: proc(a: []string, b: []string) -> bool {
	if len(a) != len(b) do return false
	for p, i in a do if p != b[i] do return false
	return true
}

@(private = "file")
ask_saved_destroy :: proc(s: ^Ask_UI_Saved) {
	h := runtime.heap_allocator()
	delete(s.key, h)
	for &c in s.custom {
		delete(c, h)
		c = ""
	}
	for &c in s.typed {
		delete(c, h)
		c = ""
	}
	for &a in s.atts do ask_att_destroy(&a)
	for &a in s.typed_atts do ask_att_destroy(&a)
	s^ = {}
}

ask_ui_saved_clear_all :: proc() {
	for &s in g_ask_saved do ask_saved_destroy(&s)
	delete(g_ask_saved)
	g_ask_saved = nil
}

@(private = "file")
ask_ui_saved_drop_key :: proc(key: string) {
	if len(key) == 0 do return
	#reverse for &s, i in g_ask_saved {
		if s.key == key {
			ask_saved_destroy(&s)
			ordered_remove(&g_ask_saved, i)
		}
	}
}

@(private = "file")
ask_ui_saved_drop_thread :: proc(thread_id: string, keep_req_id := "") {
	if len(thread_id) == 0 do return
	#reverse for &s, i in g_ask_saved {
		if len(s.key) > len(thread_id) && s.key[len(thread_id)] == '|' && strings.has_prefix(s.key, thread_id) {
			if len(keep_req_id) > 0 && s.key[len(thread_id) + 1:] == keep_req_id do continue
			ask_saved_destroy(&s)
			ordered_remove(&g_ask_saved, i)
		}
	}
}

@(private = "file")
ask_ui_has_draft_state :: proc(u: ^Ask_UI) -> bool {
	if u.q_index > 0 do return true
	for m in u.selected do if m != 0 do return true
	for c in u.custom do if len(c) > 0 do return true
	for c in u.typed do if len(c) > 0 do return true
	for a in u.atts do if len(a) > 0 do return true
	for a in u.typed_atts do if len(a) > 0 do return true
	return false
}

@(private = "file")
ask_ui_save_current :: proc(u: ^Ask_UI) {
	if u.key_len == 0 || u.sent || !ask_ui_has_draft_state(u) do return
	key := string(u.key_buf[:u.key_len])
	ask_ui_saved_drop_key(key)
	h := runtime.heap_allocator()
	if g_ask_saved == nil do g_ask_saved = make([dynamic]Ask_UI_Saved, 0, 4, h)
	if len(g_ask_saved) >= ASK_UI_SAVED_MAX {
		ask_saved_destroy(&g_ask_saved[0])
		ordered_remove(&g_ask_saved, 0)
	}
	append(&g_ask_saved, Ask_UI_Saved{})
	dst := &g_ask_saved[len(g_ask_saved) - 1]
	dst.key = strings.clone(key, h)
	dst.q_index = u.q_index
	dst.selected = u.selected
	dst.mine = u.mine
	dst.restore = u.restore
	for i in 0 ..< ASK_MAX_QUESTIONS {
		if len(u.custom[i]) > 0 do dst.custom[i] = strings.clone(u.custom[i], h)
		if len(u.typed[i]) > 0 do dst.typed[i] = strings.clone(u.typed[i], h)
		ask_att_replace(&dst.atts[i], u.atts[i][:])
		ask_att_replace(&dst.typed_atts[i], u.typed_atts[i][:])
	}
}

@(private = "file")
ask_ui_restore_saved :: proc(u: ^Ask_UI, key: string) -> bool {
	for &s, i in g_ask_saved {
		if s.key != key do continue
		u.q_index = s.q_index
		u.selected = s.selected
		u.mine = s.mine
		u.restore = s.restore
		for qi in 0 ..< ASK_MAX_QUESTIONS {
			u.custom[qi] = s.custom[qi]
			s.custom[qi] = ""
			u.typed[qi] = s.typed[qi]
			s.typed[qi] = ""
			u.atts[qi] = s.atts[qi]
			s.atts[qi] = nil
			u.typed_atts[qi] = s.typed_atts[qi]
			s.typed_atts[qi] = nil
		}
		if len(u.typed[clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1)]) > 0 ||
		   len(u.typed_atts[clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1)]) > 0 ||
		   len(u.custom[clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1)]) > 0 ||
		   len(u.atts[clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1)]) > 0 {
			u.restore = true
		}
		ask_saved_destroy(&s)
		ordered_remove(&g_ask_saved, i)
		return true
	}
	return false
}

ask_ui_reset :: proc(u: ^Ask_UI) {
	h := runtime.heap_allocator()
	for &c in u.custom {
		delete(c, h)
		c = ""
	}
	for &c in u.typed {
		delete(c, h)
		c = ""
	}
	for &a in u.atts do ask_att_destroy(&a)
	for &a in u.typed_atts do ask_att_destroy(&a)
	delete(u.shown, h)
	u.shown = ""
	u.shown_atts = false
	u.mine, u.restore = false, false
	u.q_index = 0
	u.selected = {}
	ff_ask_anim_reset(&u.anim)
	u.advance_at = 0
	u.sent = false
}

// Binds the UI state to the thread's current request; switches preserve per-request drafts across threads.
ask_ui_bind :: proc(u: ^Ask_UI, thread_id: string, p: ^Pending_Ask) {
	kb: [160]u8
	k := fmt.bprintf(kb[:], "%s|%s", thread_id, p.id)
	if k == string(u.key_buf[:u.key_len]) do return
	if u == &g_ask_ui {
		ask_ui_save_current(u)
		ask_ui_saved_drop_thread(thread_id, p.id)
	}
	ask_ui_reset(u)
	n := copy(u.key_buf[:], k)
	u.key_len = n
	if u == &g_ask_ui do _ = ask_ui_restore_saved(u, k)
}

@(private = "file")
ask_ui_for_thread :: proc(u: ^Ask_UI, thread_id: string) -> bool {
	k := string(u.key_buf[:u.key_len])
	return len(k) > len(thread_id) && k[len(thread_id)] == '|' && strings.has_prefix(k, thread_id)
}

// The composer holds `thread_id`'s words and attachments (thread_drafts.odin).
@(private = "file")
ask_ui_composer_is :: proc(app: ^App_State, thread_id: string) -> bool {
	b := &app.thread_drafts.bound
	return string(b.buf[:b.len]) == thread_id
}

@(private = "file")
ask_composer_empty :: proc(app: ^App_State) -> bool {
	return len(strings.trim_space(field_str(&app.composer_field))) == 0 && len(app.composer_attachments) == 0
}

// The card went away or another request replaced it: what it put in the composer goes too.
@(private = "file")
ask_ui_release :: proc(app: ^App_State, thread_id: string) {
	u := &g_ask_ui
	ask_ui_saved_drop_thread(thread_id)
	if !ask_ui_for_thread(u, thread_id) do return
	u.restore = false
	holds := !u.sent && (len(u.shown) > 0 || u.shown_atts || (u.mine && !ask_composer_empty(app)))
	u.mine = false
	if !holds do return
	if ask_ui_composer_is(app, thread_id) {
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
	}
	delete(u.shown, runtime.heap_allocator())
	u.shown = ""
	u.shown_atts = false
}

// Puts what question `qi` has in the composer, caret at the end: text/attachments drafted for it
// but not sent, else its committed answer and attachments.
@(private = "file")
ask_ui_put :: proc(app: ^App_State, u: ^Ask_UI, qi: int) {
	has_typed := len(u.typed[qi]) > 0 || len(u.typed_atts[qi]) > 0
	t := has_typed ? u.typed[qi] : strings.trim_space(u.custom[qi])
	atts := has_typed ? u.typed_atts[qi][:] : u.atts[qi][:]
	if len(t) == 0 && len(atts) == 0 do return
	h := runtime.heap_allocator()
	if len(atts) > 0 {
		composer_load_prompt(app, t, atts)
	} else {
		_ = field_append_text(&app.composer_field, t, true)
	}
	delete(u.shown, h)
	u.shown = strings.clone(t, h)
	u.shown_atts = len(atts) > 0
	delete(u.typed[qi], h) // in the composer now
	u.typed[qi] = ""
	ask_att_clear(&u.typed_atts[qi])
}

// Takes the composer's text and attachments out and keeps them with question `qi`, unless they
// match that question's already committed answer and attachments.
@(private = "file")
ask_ui_take :: proc(app: ^App_State, u: ^Ask_UI, qi: int) {
	if inline_has_tok(field_str(&app.composer_field)) || len(app.composer_attachments) > 0 {
		composer_inline_sync(app)
	}
	h := runtime.heap_allocator()
	cur := strings.trim_space(composer_inline_export(app, field_str(&app.composer_field)))
	same := cur == strings.trim_space(u.custom[qi]) && ask_att_equal(app.composer_attachments[:], u.atts[qi][:])
	delete(u.typed[qi], h)
	u.typed[qi] = !same && len(cur) > 0 ? strings.clone(cur, h) : ""
	if !same {
		ask_att_replace(&u.typed_atts[qi], app.composer_attachments[:])
	} else {
		ask_att_clear(&u.typed_atts[qi])
	}
	field_clear(&app.composer_field)
	composer_clear_attachments(app)
	delete(u.shown, h)
	u.shown = ""
	u.shown_atts = false
}

// What is in the composer for the question on screen. "" when the text there is not the card's, or
// a tool approval is up: then it is a note for that.
ask_ui_words :: proc(app: ^App_State, live: ^Store_Thread) -> string {
	if !g_ask_ui.mine || !ask_ui_composer_is(app, live.id) do return ""
	if _, a := approval_ui_pending(app); a != nil do return ""
	return strings.trim_space(composer_inline_export(app, field_str(&app.composer_field)))
}

ask_ui_has_composer_atts :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	if !g_ask_ui.mine || !ask_ui_composer_is(app, live.id) do return false
	if _, a := approval_ui_pending(app); a != nil do return false
	return len(app.composer_attachments) > 0
}

// Before other text is put in the composer (a queued message to edit, a stashed prompt): that text
// is the person's, so the card must not move or delete it.
ask_ui_composer_taken :: proc(app: ^App_State) {
	u := &g_ask_ui
	live := app_active_store_thread(app)
	if live == nil || !u.mine || u.sent || !ask_ui_for_thread(u, live.id) do return
	if len(ask_ui_words(app, live)) > 0 || ask_ui_has_composer_atts(app, live) {
		ask_ui_take(app, u, clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1))
	}
	delete(u.shown, runtime.heap_allocator())
	u.shown = ""
	u.shown_atts = false
	u.mine, u.restore = false, true
}

// The composer as the card sees it, before anything acts on it.
@(private = "file")
ask_ui_sync :: proc(app: ^App_State, u: ^Ask_UI, live: ^Store_Thread, p: ^Pending_Ask) {
	if !ask_ui_composer_is(app, live.id) || !ask_composer_empty(app) do return
	u.mine = true
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	if len(u.shown) > 0 || u.shown_atts { // emptied by hand: the question has no typed answer or attachments now
		h := runtime.heap_allocator()
		delete(u.custom[qi], h)
		u.custom[qi] = ""
		delete(u.typed[qi], h)
		u.typed[qi] = ""
		ask_att_clear(&u.atts[qi])
		ask_att_clear(&u.typed_atts[qi])
		delete(u.shown, h)
		u.shown = ""
		u.shown_atts = false
	}
	if u.restore {
		u.restore = false
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
		ask_ui_put(app, u, qi)
	}
}

// The composer's text/attachments under `key` belong to the card (thread_drafts.odin keeps them out of the draft).
ask_ui_holds_composer :: proc(app: ^App_State, key: string) -> bool {
	u := &g_ask_ui
	if u.sent || u.restore || !ask_ui_for_thread(u, key) || !ask_ui_composer_is(app, key) do return false
	return len(u.shown) > 0 || u.shown_atts || (u.mine && !ask_composer_empty(app))
}

// Before the composer is put away under `key` (thread_drafts.odin): the card's text and attachments
// stay with the card and come back with the chat.
ask_ui_composer_leave :: proc(app: ^App_State, key: string) {
	u := &g_ask_ui
	if !ask_ui_holds_composer(app, key) do return
	ask_ui_take(app, u, clamp(u.q_index, 0, ASK_MAX_QUESTIONS - 1))
	u.restore = true
}

// Shows question `to`: the composer's text and attachments stay with the question they were made for.
// `carry`: they were typed while a pick was about to move on, so they are for `to`.
@(private = "file")
ask_ui_goto :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, to: int, carry := false) {
	u := &g_ask_ui
	from := clamp(u.q_index, 0, len(p.questions) - 1)
	u.q_index = to
	ff_ask_anim_reset(&u.anim)
	u.advance_at = 0
	_, appr := approval_ui_pending(app)
	if !u.mine || appr != nil || !ask_ui_composer_is(app, live.id) {
		delete(u.shown, runtime.heap_allocator())
		u.shown = ""
		u.shown_atts = false
		u.restore = true
		return
	}
	u.restore = false
	if carry {
		if len(u.typed[to]) == 0 && len(u.custom[to]) == 0 && len(u.typed_atts[to]) == 0 && len(u.atts[to]) == 0 do return
		if inline_has_tok(field_str(&app.composer_field)) || len(app.composer_attachments) > 0 do composer_inline_sync(app)
		typed := strings.clone(composer_inline_export(app, field_str(&app.composer_field)), context.temp_allocator)
		carried_atts := make([dynamic]string, 0, len(app.composer_attachments), context.temp_allocator)
		for a in app.composer_attachments do append(&carried_atts, strings.clone(a, context.temp_allocator))
		field_clear(&app.composer_field)
		composer_clear_attachments(app)
		ask_ui_put(app, u, to)
		for a in carried_atts do _ = composer_add_attachment(app, a, false)
		if len(typed) > 0 do _ = field_append_text(&app.composer_field, typed, true)
		return
	}
	ask_ui_take(app, u, from)
	ask_ui_put(app, u, to)
}

// Next or ⌘↵ on a multiple-choice question: the box (words and/or attachments) is part of the
// answer. An answer shown again is replaced by it as edited; new words follow the picks; attachments
// alone supplement the picked options.
@(private = "file")
ask_ui_commit_words :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, qi: int) {
	u := &g_ask_ui
	if !u.mine || !ask_ui_composer_is(app, live.id) do return
	if _, a := approval_ui_pending(app); a != nil do return
	if inline_has_tok(field_str(&app.composer_field)) || len(app.composer_attachments) > 0 {
		composer_inline_sync(app)
	}
	has_atts := len(app.composer_attachments) > 0
	words := strings.trim_space(composer_inline_export(app, field_str(&app.composer_field)))
	if len(words) == 0 && !has_atts do return
	h := runtime.heap_allocator()
	only_atts := has_atts && (len(words) == 0 || text_only_atts(words, app.composer_attachments[:]))
	if has_atts {
		ask_att_replace(&u.atts[qi], app.composer_attachments[:])
	} else {
		ask_att_clear(&u.atts[qi])
	}
	if !only_atts && len(words) > 0 {
		picks := len(strings.trim_space(u.custom[qi])) == 0 ? ask_ui_answer_for(u, &p.questions[qi], qi) : ""
		answer := len(picks) > 0 ? strings.concatenate({picks, ", ", words}, h) : strings.clone(words, h)
		delete(u.custom[qi], h)
		u.custom[qi] = answer
		u.selected[qi] = 0
	} else if u.selected[qi] == 0 && len(words) > 0 {
		delete(u.custom[qi], h)
		u.custom[qi] = strings.clone(words, h)
	}
	ask_ui_take(app, u, qi)
	delete(u.typed[qi], h)
	u.typed[qi] = ""
	ask_att_clear(&u.typed_atts[qi])
	ask_ui_put(app, u, qi) // the whole answer (and attachments), in case it cannot be sent yet
}

// The active chat's open question, if the card should show.
ask_ui_pending :: proc(app: ^App_State) -> (^Store_Thread, ^Pending_Ask) {
	live := app_active_store_thread(app)
	if live == nil do return nil, nil
	if !pending_ask_active(&live.pending_ask) {
		ask_ui_release(app, live.id) // withdrawn, answered on the phone, the turn stopped
		return nil, nil
	}
	u := &g_ask_ui
	if ask_ui_for_thread(u, live.id) && string(u.key_buf[len(live.id) + 1:u.key_len]) != live.pending_ask.id do ask_ui_release(app, live.id) // another question replaced it
	ask_ui_bind(u, live.id, &live.pending_ask)
	if u.sent do return nil, nil
	if _, a := approval_ui_pending(app); a != nil {
		// The composer is the approval's: a typed answer left there would be sent as its deny note.
		ask_ui_composer_leave(app, live.id)
		return live, &live.pending_ask
	}
	ask_ui_sync(app, u, live, &live.pending_ask)
	return live, &live.pending_ask
}

// The question of a chat without the focus, with the picks made in it. They are borrowed: to read, this frame.
ask_rest :: proc(live: ^Store_Thread) -> (u: Ask_UI, p: ^Pending_Ask) {
	if !pending_ask_active(&live.pending_ask) do return
	kb: [160]u8
	k := fmt.bprintf(kb[:], "%s|%s", live.id, live.pending_ask.id)
	if g := &g_ask_ui; k == string(g.key_buf[:g.key_len]) {
		if g.sent do return
		u.q_index, u.selected, u.custom, u.atts = g.q_index, g.selected, g.custom, g.atts
	} else do for &s in g_ask_saved do if s.key == k do u.q_index, u.selected, u.custom, u.atts = s.q_index, s.selected, s.custom, s.atts
	return u, &live.pending_ask
}

ask_ui_answer_for :: proc(u: ^Ask_UI, q: ^Agent_Question, qi: int, allocator := context.temp_allocator) -> string {
	if qi < len(u.custom) && len(strings.trim_space(u.custom[qi])) > 0 do return strings.trim_space(u.custom[qi])
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	mask := qi < len(u.selected) ? u.selected[qi] : 0
	for &o, oi in q.options {
		if oi >= 32 || mask & (1 << u32(oi)) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, o.label)
	}
	return strings.to_string(sb)
}

daemon_client_ask_answer :: proc(c: ^Daemon_Client, thread_id, id: string, answers: []string, attachments: [][]string = nil) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"ask_answer","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"answers":[`)
	for a, i in answers {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, a)
	}
	strings.write_byte(&sb, ']')
	has_any_att := false
	for group in attachments do if len(group) > 0 { has_any_att = true; break }
	if has_any_att {
		strings.write_string(&sb, `,"attachments":[`)
		for group, i in attachments {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_byte(&sb, '[')
			for p, j in group {
				if j > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, p)
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_ask_dismiss :: proc(c: ^Daemon_Client, thread_id, id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"ask_dismiss","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

@(private = "file")
ask_ui_has_answer :: proc(u: ^Ask_UI, q: ^Agent_Question, qi: int) -> bool {
	return len(ask_ui_answer_for(u, q, qi)) > 0 || (qi < len(u.atts) && len(u.atts[qi]) > 0)
}

@(private = "file")
ask_ui_submit :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) {
	u := &g_ask_ui
	answers := make([]string, len(p.questions), context.temp_allocator)
	atts := make([][]string, len(p.questions), context.temp_allocator)
	for &q, qi in p.questions {
		answers[qi] = ask_ui_answer_for(u, &q, qi)
		if qi < len(u.atts) do atts[qi] = u.atts[qi][:]
	}
	u.advance_at = 0
	// Hidden only once the answer is on its way: offline, the card stays to be answered again.
	if daemon_client_connected(&app.client) && daemon_client_ask_answer(&app.client, live.id, p.id, answers, atts) {
		ask_ui_release(app, live.id)
		u.sent = true
		// Words and attachments drafted for a question that was answered with a pick were not sent: they are not lost.
		f := &app.composer_field
		for w, qi in u.typed {
			if len(u.custom[qi]) > 0 do continue
			has_w := len(w) > 0
			has_a := len(u.typed_atts[qi]) > 0 && len(u.atts[qi]) == 0
			if !has_w && !has_a do continue
			if has_a && f.len == 0 && len(app.composer_attachments) == 0 {
				composer_load_prompt(app, w, u.typed_atts[qi][:])
				continue
			}
			if has_a do for a in u.typed_atts[qi] do _ = composer_add_attachment(app, a, false)
			if has_w {
				f.cursor, f.sel_anchor = f.len, -1
				if f.len > 0 do _ = field_append_text(f, "\n", true)
				_ = field_append_text(f, w, true)
			}
		}
	} else if ask_composer_empty(app) {
		u.restore = true // the card stays, and so do the words and attachments
	}
}

// Next question, or submit after the last one. Needs an answer (text, option, or attachment) for the current question.
ask_ui_advance :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, carry := false) -> bool {
	u := &g_ask_ui
	u.advance_at = 0
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	if !ask_ui_has_answer(u, &p.questions[qi], qi) do return false
	if qi < len(p.questions) - 1 {
		ask_ui_goto(app, live, p, qi + 1, carry)
		return true
	}
	ask_ui_submit(app, live, p)
	return true
}

ask_ui_pick :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, oi: int) {
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	if oi < 0 || oi >= len(q.options) || oi >= 32 do return
	h := runtime.heap_allocator()
	if len(strings.trim_space(u.custom[qi])) > 0 {
		delete(u.custom[qi], h)
		u.custom[qi] = ""
		ask_att_clear(&u.atts[qi])
		if (len(u.shown) > 0 || u.shown_atts) && ask_ui_composer_is(app, live.id) { // the typed answer it showed goes with it
			field_clear(&app.composer_field)
			composer_clear_attachments(app)
			delete(u.shown, h)
			u.shown = ""
			u.shown_atts = false
		}
	} else if !q.multi_select && u.advance_at <= 0 {
		has_atts := ask_ui_has_composer_atts(app, live)
		words := ask_ui_words(app, live)
		if has_atts && (len(words) == 0 || text_only_atts(words, app.composer_attachments[:]) || p.provider == "acp") {
			// Supplement the picked option with the attached files/images.
			if inline_has_tok(field_str(&app.composer_field)) || len(app.composer_attachments) > 0 do composer_inline_sync(app)
			ask_att_replace(&u.atts[qi], app.composer_attachments[:])
			field_clear(&app.composer_field)
			composer_clear_attachments(app)
			delete(u.shown, h)
			u.shown = ""
			u.shown_atts = false
			delete(u.typed[qi], h)
			u.typed[qi] = ""
			ask_att_clear(&u.typed_atts[qi])
		} else if len(words) > 0 || has_atts {
			ask_ui_take(app, u, qi) // not sent: kept with this question. What is typed from here on is for the next.
		}
	}
	u.anim.highlight = oi
	if q.multi_select {
		u.selected[qi] ~= 1 << u32(oi)
		return
	}
	u.selected[qi] = 1 << u32(oi)
	u.advance_at = app.elapsed_sec + ASK_UI_ADVANCE_DELAY
}

ask_ui_dismiss :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) {
	if !daemon_client_connected(&app.client) || !daemon_client_ask_dismiss(&app.client, live.id, p.id) do return
	ask_ui_release(app, live.id)
	g_ask_ui.sent = true
	ff_ask_anim_reset(&g_ask_ui.anim)
}

// Runs a due auto-advance. Returns true while one is pending (keep frames coming).
ask_ui_tick :: proc(app: ^App_State) -> bool {
	u := &g_ask_ui
	if u.advance_at <= 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil {
		u.advance_at = 0
		return false
	}
	if app.elapsed_sec >= u.advance_at do _ = ask_ui_advance(app, live, p, carry = true)
	return u.advance_at > 0
}

// Composer submit while a question is open: the text (and any attached files) answers the current question.
ask_ui_intercept_submit :: proc(app: ^App_State, text: string, raw_with_paths := "") -> bool {
	if cgo_sending() do return false // composer_go.odin
	if approval_ui_intercept_submit(app, len(raw_with_paths) > 0 ? raw_with_paths : text) do return true // approvals_ui.odin
	live, p := ask_ui_pending(app)
	if p == nil do return false
	tr_txt := strings.trim_space(text)
	has_atts := len(app.composer_attachments) > 0
	if len(tr_txt) == 0 && !has_atts do return true
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	h := runtime.heap_allocator()
	if p.provider == "acp" {
		// `agy` interaction_* prompts accept only one of the offered optionIds, optionally supplemented by attachments.
		q := &p.questions[qi]
		clean := tr_txt
		if has_atts {
			// Strip inline attachment refs like "[Image 1]" when matching an option label.
			sb := strings.builder_make(context.temp_allocator)
			pos := 0
			ref, ok := inline_ref_next(tr_txt, 0, app.composer_attachments[:])
			for ok {
				strings.write_string(&sb, tr_txt[pos:ref.at])
				pos = ref.end
				ref, ok = inline_ref_next(tr_txt, pos, app.composer_attachments[:])
			}
			strings.write_string(&sb, tr_txt[pos:])
			clean = strings.trim_space(strings.to_string(sb))
		}
		for &o, oi in q.options {
			if strings.equal_fold(strings.trim_space(o.label), clean) {
				if has_atts do ask_att_replace(&u.atts[qi], app.composer_attachments[:])
				else do ask_att_clear(&u.atts[qi])
				field_clear(&app.composer_field)
				composer_clear_attachments(app)
				delete(u.shown, h)
				u.shown = ""
				u.shown_atts = false
				ask_ui_pick(app, live, p, oi)
				_ = ask_ui_advance(app, live, p)
				return true
			}
		}
		return false
	}
	delete(u.custom[qi], h)
	u.custom[qi] = strings.clone(tr_txt, h)
	if has_atts {
		ask_att_replace(&u.atts[qi], app.composer_attachments[:])
	} else {
		ask_att_clear(&u.atts[qi])
	}
	u.selected[qi] = 0
	delete(u.typed[qi], h)
	u.typed[qi] = ""
	ask_att_clear(&u.typed_atts[qi])
	delete(u.shown, h)
	u.shown = ""
	u.shown_atts = false
	u.restore = false
	field_clear(&app.composer_field)
	composer_clear_attachments(app)
	_ = ask_ui_advance(app, live, p)
	return true
}

ask_ui_placeholder :: proc(app: ^App_State) -> (string, bool) {
	if aph, ok := approval_ui_placeholder(app); ok do return aph, true // approvals_ui.odin
	_, p := ask_ui_pending(app)
	if p == nil || p.provider == "acp" do return "", false
	return tr(app.locale, .Ask_Own_Answer), true
}

// Keys for the card stack above the composer (tool approvals -> agent questions -> event
// approvals). While the composer is empty: 1-9 pick, Up/Down move the Fluid_Hover highlight,
// Left steps back (also from the start of text the card put there), Enter confirms, Esc dismisses.
// ⌘↵ commits multi-select.
ask_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	// The "/" and "@" menu owns arrows, Tab, Enter and Esc while it is open (mention_popup_handle_key).
	if app.mention_popup.open do return false
	if approval_ui_handle_key(app, ev) do return true // approvals_ui.odin: the card nearest the composer answers first
	if mcpx_elicit_ui_handle_key(app, ev) do return true // mcpx_elicit.odin: interactive MCP elicitation form
	if app.beh.overlay_count > 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil do return events_approval_handle_key(app, ev) // events_view.odin
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	// ⌘↵ / Ctrl+↵ commits multi-select from anywhere in the chat.
	if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 && (ev.mods & MOD_ALT) == 0 && q.multi_select {
		ask_ui_commit_words(app, live, p, qi)
		if ask_ui_has_answer(u, q, qi) {
			_ = ask_ui_advance(app, live, p)
			return true
		}
	}
	if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	empty := ask_composer_empty(app)
	#partial switch ev.key {
	case .Escape:
		ask_ui_dismiss(app, live, p)
		return true
	case .Up, .Down:
		if !empty || len(q.options) == 0 do return false
		if ff_ask_scroll_in_row(&u.anim, &u.hit, ev.key == .Down) do return true
		ff_ask_move_highlight(&u.anim, min(len(q.options), FF_ASK_MAX_OPTS), ev.key == .Down)
		return true
	case .Left:
		// Or with the caret at the start of the card's text: a fresh press, not a held one running out.
		f := &app.composer_field
		_, _, has_sel := field_sel_range(f)
		at_start := u.mine && field_cursor(f) == 0 && !has_sel && f.marked_len == 0 && (ev.mods & MOD_SHIFT) == 0 && ev.phase & KEY_PHASE_REPEAT == 0
		if !(empty || at_start) || u.q_index <= 0 do return false
		ask_ui_goto(app, live, p, qi - 1)
		return true
	case .Enter:
		if !empty || (ev.mods & MOD_SHIFT) != 0 do return false
		if q.multi_select {
			if !ask_ui_has_answer(u, q, qi) && u.anim.highlight >= 0 {
				ask_ui_pick(app, live, p, u.anim.highlight)
			} else {
				_ = ask_ui_advance(app, live, p)
			}
		} else if u.anim.highlight >= 0 {
			ask_ui_pick(app, live, p, u.anim.highlight)
			_ = ask_ui_advance(app, live, p)
		} else {
			_ = ask_ui_advance(app, live, p)
		}
		return true
	}
	return false
}

// Which card the keys belong to: the tool approval, else the question, else the outbound message
// approval (the same order ask_ui_handle_key tries them in). .None while the composer has text or
// attachments, or something is open over the chat: digits are text then, and no card shows numbers.
Ask_Keys_Owner :: enum u8 {
	None,
	Approval,
	Question,
	Outbound,
}

ask_keys_owner :: proc(app: ^App_State) -> Ask_Keys_Owner {
	if !ask_composer_empty(app) || app.beh.overlay_count > 0 do return .None
	if _, a := approval_ui_pending(app); a != nil do return .Approval
	if _, p := ask_ui_pending(app); p != nil do return .Question
	if events_approval_keys_live(app) do return .Outbound // events_view.odin
	return .None
}

// Typed text where it would reach the composer: a digit shown on the card that owns the keys picks
// that option (a single-choice question answers, a multiple-choice one toggles); Space picks the
// question's highlighted row. Anything else, and every key once the composer has text, stays text.
ask_ui_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if mcpx_elicit_ui_handle_text(app, ev) do return true // mcpx_elicit.odin: typing into elicitation inputs
	if ev.kind != .Text || ev.text_len != 1 || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	switch ask_keys_owner(app) {
	case .None:
		return false
	case .Approval:
		return approval_ui_handle_text(app, ev) // approvals_ui.odin
	case .Outbound:
		return events_approval_handle_text(app, ev) // events_view.odin
	case .Question:
	}
	live, p := ask_ui_pending(app)
	if p == nil do return false
	u := &g_ask_ui
	q := &p.questions[clamp(u.q_index, 0, len(p.questions) - 1)]
	if ev.text[0] == ' ' {
		if u.anim.highlight < 0 || u.anim.highlight >= len(q.options) do return false
		ask_ui_pick(app, live, p, u.anim.highlight)
		return true
	}
	oi, ok := ff_ask_digit_from_text(ev)
	if !ok || oi >= len(q.options) do return false // no number shown, so it is text
	if oi != u.anim.highlight do u.anim.reveal = 1 // the one being read stays where it is
	ask_ui_pick(app, live, p, oi)
	return true
}

// The wheel over the question card, when its options do not all fit.
ask_ui_wheel :: proc(x, y, dy: f32, phase: i32) -> bool {
	return ff_ask_wheel(&g_ask_ui.anim, &g_ask_ui.hit, x, y, dy, phase) || fam_ask_wheel(x, y, dy, phase) // ff_ask_card.odin
}

ask_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	if mcpx_elicit_ui_click(app, mx, my) do return true // mcpx_elicit.odin
	u := &g_ask_ui
	if u.hit.card_r.w <= 0 || !rect_contains(u.hit.card_r, mx, my) do return false
	live, p := ask_ui_pending(app)
	if p == nil do return true
	if u.hit.dismiss_r.w > 0 && rect_contains(u.hit.dismiss_r, mx, my) {
		ask_ui_dismiss(app, live, p)
		return true
	}
	if u.hit.back_r.w > 0 && rect_contains(u.hit.back_r, mx, my) {
		ask_ui_goto(app, live, p, max(0, u.q_index - 1))
		return true
	}
	if u.hit.submit_r.w > 0 && rect_contains(u.hit.submit_r, mx, my) {
		ask_ui_commit_words(app, live, p, clamp(u.q_index, 0, len(p.questions) - 1))
		_ = ask_ui_advance(app, live, p)
		return true
	}
	if !rect_contains(u.hit.list_r, mx, my) do return true
	for i in 0 ..< u.hit.opt_n {
		if rect_contains(u.hit.opt_r[i], mx, my) {
			ask_ui_pick(app, live, p, i)
			return true
		}
	}
	return true
}

// ── Layout + drawing ─────────────────────────────────────────────────────────

ask_ui_build_spec :: proc(u: ^Ask_UI, p: ^Pending_Ask, loc: Locale, compact: bool, opts_buf: ^[FF_ASK_MAX_OPTS]FF_Ask_Option) -> FF_Ask_Spec {
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	mask := u.selected[qi]
	has_custom := len(strings.trim_space(u.custom[qi])) > 0

	n := min(len(q.options), FF_ASK_MAX_OPTS)
	for oi in 0 ..< n {
		o := &q.options[oi]
		on := !has_custom && oi < 32 && (mask & (1 << u32(oi))) != 0
		opts_buf[oi] = FF_Ask_Option{
			title       = o.label,
			description = o.description,
			selected    = on,
		}
	}

	header := ""
	counter := ""
	if len(p.questions) > 1 {
		if len(q.header) > 0 {
			header = q.header
			counter = fmt.tprintf("%d of %d", qi + 1, len(p.questions))
		} else {
			header = fmt.tprintf("Question %d of %d", qi + 1, len(p.questions))
		}
	} else {
		header = len(q.header) > 0 ? q.header : tr(loc, .Ask_Question)
	}

	return FF_Ask_Spec{
		header       = header,
		counter      = counter,
		title        = q.question,
		options      = opts_buf[:n],
		multi        = q.multi_select,
		can_dismiss  = true,
		dismiss_tip  = tr(loc, .Ask_Dismiss),
		show_back    = qi > 0,
		back_label   = tr(loc, .Ask_Back),
		show_submit  = q.multi_select,
		submit_label = qi < len(p.questions) - 1 ? tr(loc, .Q_Next) : tr(loc, .Q_Submit),
		submit_ready = ask_ui_has_answer(u, q, qi),
		submit_key   = "⌘↵",
		compact      = compact,
		wrap_titles  = true,
	}
}

// The tallest the card may be above what is docked under it.
ask_ui_max_h :: proc(u: ^Ask_UI, approval_h: f32) -> f32 {
	return u.room > 0 ? max(1.0, (u.room - approval_h) * ASK_UI_MAX_SHARE) : 0
}

ask_card_height :: proc(p: ^Pending_Ask, w: f32, loc: Locale = .EN, compact: bool = false, max_h: f32 = 0) -> f32 {
	u := &g_ask_ui
	if p == nil || len(p.questions) == 0 do return 0
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := ask_ui_build_spec(u, p, loc, compact, &opts)
	spec.max_h = max_h
	return ff_ask_card_height(&spec, w)
}

// Space the docked card takes above the composer (0 when no question is open).
ask_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	ap := approval_dock_pad(app, comp_w) // approvals_ui.odin: tool approvals dock under the question
	el := mcpx_elicit_dock_pad(app, comp_w) // mcpx_elicit.odin: MCP form elicitations
	base := ap + el
	_, p := ask_ui_pending(app)
	if p == nil do return base > 0 ? base : fam_ask_pad(app, comp_w) // family_ask.odin: a question of an agent it sent
	return base + ask_card_height(p, max(160.0, comp_w), app.locale, app.size_tier == .Compact, ask_ui_max_h(&g_ask_ui, base)) + 8.0
}

// Draws the card above the composer stack. `below_in` is what already sits between the card and
// the composer (queue tray, event approval card). Returns true while an auto-advance or spring
// animation needs another frame.
draw_ask_card :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_in: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32 = 0.016) -> bool {
	appr_h, appr_anim := draw_approval_card(dl, app, comp_r, below_in, th, mx, my, blocked, dt) // approvals_ui.odin
	el_h, el_anim := draw_mcpx_elicit_card(dl, app, comp_r, below_in + appr_h, th, mx, my, blocked || appr_h > 0, dt) // mcpx_elicit.odin
	below_h := below_in + appr_h + el_h
	u := &g_ask_ui
	u.hit = {}
	animating := appr_anim || el_anim || ask_ui_tick(app)
	live, p := ask_ui_pending(app)
	if p == nil do return animating || fam_ask_draw(dl, app, comp_r, below_h, th, mx, my, blocked || appr_h > 0 || el_h > 0, dt)

	compact := app.size_tier == .Compact
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := ask_ui_build_spec(u, p, app.locale, compact, &opts)
	spec.submit_ready |= spec.multi && (len(ask_ui_words(app, live)) > 0 || ask_ui_has_composer_atts(app, live)) // Next sends them too
	spec.hide_keys = ask_keys_owner(app) != .Question
	spec.max_h = ask_ui_max_h(u, appr_h + el_h)
	w := max(160.0, comp_r.w)
	h := ff_ask_card_height(&spec, w)
	r := Rect{comp_r.x, comp_r.y - below_h - 8.0 - h, w, h}
	card_anim := false
	q0 := dl.count
	u.hit, card_anim = draw_ff_ask_card(dl, r, &spec, &u.anim, th, mx, my, blocked, dt, 0)
	phone_hand_card_rec(dl, .Question, live.id, p.id, q0, u.q_index, &spec) // phone_hand.odin
	return animating || card_anim || u.advance_at > 0
}

// ── Every card over the composer ─────────────────────────────────────────────

// The room they take: a reply to send out (events_view.odin), what draw_ask_card docks above it, and their gaps.
composer_cards_pad :: proc(app: ^App_State, live: ^Store_Thread, comp_w: f32) -> f32 {
	if live == nil do return 0
	ap := composer_approval_card_height(app.client.state.pending_approvals[:], live.id, app.events_view.editing_appr_n > 0, comp_w, app.size_tier == .Compact)
	return (ap > 0 ? ap + 8.0 : 0) + ask_dock_pad(app, comp_w)
}

// The cards of the chat with the focus, on its own or in a split. Those of a split's other chats: split_rest_cards.
composer_cards_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, comp_r: Rect, th: ^Theme, mx, my: f32, blocked: bool, out_ime_rect: ^[4]f32, dt: f32) -> (anim: bool) {
	compact := app.size_tier == .Compact
	pending := app.client.state.pending_approvals[:]
	anim |= draw_composer_approval_card(dl, comp_r, 0, pending, live.id, &app.events_view, th, mx, my, blocked, out_ime_rect, dt, compact, ask_keys_owner(app) != .Outbound)
	below := composer_approval_card_height(pending, live.id, app.events_view.editing_appr_n > 0, comp_r.w, compact)
	if below > 0 do below += 8.0
	q0 := dl.count
	anim |= draw_ask_card(dl, app, comp_r, below, th, mx, my, blocked, dt)
	anim |= phone_hand_card_draw(dl, live.id, g_perm_ui.card_hit.card_r.w > 0 || g_ask_ui.hit.card_r.w > 0, th, dt) // phone_hand.odin
	turn_pages_pick(live.id) // a split drew every chat's
	turn_pages_draw_flight(dl, q0, th) // turn_pages.odin
	return
}

// No chat has the focus: nothing of a card drawn before is there to click.
composer_cards_gone :: proc(app: ^App_State) {
	app.events_view.approval_hit = {approval_idx = -1}
	g_ask_ui.hit = {}
	g_perm_ui.card_hit = {}
	ae_ui_reset_hits()
}

// ── History: what the person answered ────────────────────────────────────────
// An answer is a step of the turn: its page (turn_pages.odin) and its line in the work log say it. Only
// what no step tells is drawn under the reply.

ASK_ROW_H   :: f32(22.0)
ASK_ATT_H   :: f32(36.0)
ASK_ATT_GAP :: f32(6.0)
ASK_ATT_TOP :: f32(4.0)

ask_words_answered :: proc(loc: Locale) -> string {return tp_say(loc, "You answered", "Respondiste", "你回答了", "回答:", "답변:")}

// What the person answered to step `key`, "" when they didn't.
ask_step_answer :: proc(m: ^Store_Message, key: int, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for &a in m.asked do if ask_answers_step(m, &a, key) {
		part := a.answer
		if len(a.attachments) > 0 && (len(part) == 0 || text_only_atts(part, a.attachments[:])) {
			part = len(a.attachments) == 1 ? att_base_name(a.attachments[0]) : fmt.tprintf("%s +%d", att_base_name(a.attachments[0]), len(a.attachments) - 1)
		}
		if len(part) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, part)
	}
	return strings.to_string(sb)
}

// The steps as the work log names them: a question's says what was answered, a refused one that it wasn't done.
ask_label_steps :: proc(m: ^Store_Message, steps: []string, src: []int, loc: Locale) -> []string {
	out := steps
	for s, i in steps {
		key := i < len(src) ? src[i] : i
		denied := key < len(m.step_meta) && m.step_meta[key].status == .Denied
		if !denied && !ask_step_is(s) do continue
		if raw_data(out) == raw_data(steps) {
			out = make([]string, len(steps), context.temp_allocator)
			copy(out, steps)
		}
		if denied {
			out[i] = fmt.tprintf("%s %s", ask_words_denied(loc), ask_denied_what(s))
		} else if ans := ask_step_answer(m, key); len(ans) > 0 {
			out[i] = fmt.tprintf("%s %s", ask_words_answered(loc), ans)
		} else {
			out[i] = ask_words_unanswered(loc)
		}
	}
	return out
}

ask_words_denied :: proc(loc: Locale) -> string {return tp_say(loc, "Didn't", "No:", "未", "拒否:", "거부:")}

// "Push the branch" → "push the branch", to go after "Didn't".
ask_denied_what :: proc(label: string, allocator := context.temp_allocator) -> string {
	l := strings.trim_prefix(label, "Denied: ")
	if len(l) == 0 do return ""
	return strings.concatenate({strings.to_lower(l[:1], context.temp_allocator), l[1:]}, allocator)
}

ask_label_stands :: proc(label: string) -> bool {
	for loc in Locale do if strings.has_prefix(label, ask_words_answered(loc)) || label == ask_words_unanswered(loc) do return true
	return false
}

ask_words_unanswered :: proc(loc: Locale) -> string {return tp_say(loc, "Asked you, no answer", "Te preguntó, sin respuesta", "向你提问，未回答", "質問あり・未回答", "질문함, 응답 없음")}

@(private = "file")
ask_row_left :: proc(m: ^Store_Message, a: ^Message_Ask_Answer, steps_shown: bool) -> bool {
	if ask_is_approval(a) {
		if !a.denied do return false // it ran
		if steps_shown do for s in m.step_meta do if s.status == .Denied do return false
		return true
	}
	if len(a.attachments) > 0 do return true // compact thumbnails show under the reply
	if steps_shown do for _, i in m.steps do if ask_answers_step(m, a, i) do return false
	return true
}

// Left-aligned compact thumbnail / file chip row matching Diri's composer attachment strip
// (36pt tiles, 10pt radius, no remove badge). Returns its height (0 when empty).
@(private = "file")
ask_answered_atts_draw :: proc(dl: ^Draw_List, atts: []string, x, y, w: f32, th: ^Theme, zoom_key: u64 = 0) -> f32 {
	if len(atts) == 0 do return 0
	max_w := max(ASK_ATT_H, w)
	ax := x
	ay := y
	rows := 1
	outline := th != nil ? (th.dark ? Color{1, 1, 1, 0.10} : Color{0, 0, 0, 0.10}) : Color{}
	for p, ai in atts {
		is_img := attachment_is_image(p)
		is_vid := !is_img && attachment_is_video(p)
		is_media := is_img || is_vid
		tile_w: f32 = is_media ? ASK_ATT_H : min(max(72.0, measure_text(att_base_name(p), 11.5, .Regular) + 36.0), min(180.0, max_w))
		if ax > x && ax + tile_w > x + max_w {
			ax = x
			ay += ASK_ATT_H + ASK_ATT_GAP
			rows += 1
		}
		pr := Rect{ax, ay, tile_w, ASK_ATT_H}
		ax += tile_w + ASK_ATT_GAP
		if dl == nil || th == nil do continue
		draw_rect(dl, pr, th.surfaces[1], 10.0, outline, 1.0)
		if is_media {
			ir := rect_inset(pr, 1.0)
			iw, ih, u0, v0, u1, v1: f32
			cp := strings.clone_to_cstring(p, context.temp_allocator)
			st := diri_os_image_slot(cp, &iw, &ih, &u0, &v0, &u1, &v1)
			lifted := zoom_key != 0 && zoom_thumb(dl, ir, p, zoom_key | u64(ai), true, 9.0, is_video = is_vid)
			if !lifted {
				if st == 1 {
					cu0, cv0, cu1, cv1 := zoom_cover_uv_for(ir, iw, ih, u0, v0, u1, v1)
					draw_image_rect(dl, ir, cu0, cv0, cu1, cv1, 9.0)
					if is_vid do zoom_draw_play_badge(dl, ir, true)
				} else if is_vid {
					draw_rect(dl, ir, th.surfaces[2], 9.0)
					zoom_draw_play_badge(dl, ir, true)
				} else {
					draw_ui_icon(dl, .File_06, pr.x + pr.w * 0.5, pr.y + pr.h * 0.5, 13.0, th.text_muted)
				}
			}
		} else {
			icr := Rect{pr.x + 6.0, pr.y + ASK_ATT_H * 0.5 - 8, 16, 16}
			if zoom_key == 0 || !audio_tile_draw(dl, pr, icr, p, 10.0, th.text_muted, th) do draw_ui_icon(dl, att_icon(p), icr.x + 8, icr.y + 8, 12.5, th.text_muted) // audio_player.odin
			draw_text_ellipsized(dl, att_base_name(p), pr.x + 25.0, pr, max(12.0, pr.w - 34.0), 11.5, th.text_secondary, .Regular)
		}
	}
	return f32(rows) * ASK_ATT_H + f32(max(0, rows - 1)) * ASK_ATT_GAP
}

// Height of the rows (and draws them when dl != nil).
ask_answered_rows :: proc(dl: ^Draw_List, m: ^Store_Message, x, y, w: f32, th: ^Theme, locale: Locale, steps_shown := false, zoom_key: u64 = 0) -> f32 {
	cy := y
	for &a, ai in m.asked {
		if !ask_row_left(m, &a, steps_shown) do continue
		has_atts := len(a.attachments) > 0
		if dl != nil {
			row := Rect{x, cy, w, ASK_ROW_H}
			only_atts := has_atts && (len(a.answer) == 0 || text_only_atts(a.answer, a.attachments[:]))
			lead, what := ask_words_answered(locale), only_atts ? "" : (len(a.answer) > 0 ? a.answer : tr(locale, .Ask_No_Answer))
			if a.denied {
				label := len(a.header) > 0 ? a.header : a.question
				lead, what = a.answer, label
			}
			lw := min(measure_text(lead, 13.0), w * 0.6)
			draw_text_ellipsized(dl, lead, x, row, lw + 1, 13.0, th.text_muted)
			if len(what) > 0 {
				disp := has_atts ? inline_refs_to_runes(what, a.attachments[:]) : what
				old_ctx := inline_ctx_set(inline_ctx_make(th, a.attachments[:]))
				draw_text_ellipsized(dl, disp, x + lw + 5, row, max(0, w - lw - 5), 13.0, th.text_secondary)
				inline_ctx_restore(old_ctx)
			}
		}
		cy += ASK_ROW_H
		if has_atts {
			zk := zoom_key != 0 ? (zoom_key | u64((ai & 7) << 4)) : 0
			ah := ask_answered_atts_draw(dl, a.attachments[:], x, cy + ASK_ATT_TOP, w, th, zk)
			cy += ASK_ATT_TOP + ah + 4.0
		}
	}
	return cy > y ? cy - y + 8.0 : 0
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
ask_test_pending :: proc(multi: bool, n_questions: int) -> Store_Thread {
	th := Store_Thread{id = strings.clone("t-ui"), running = true}
	th.pending_ask = Pending_Ask{id = strings.clone("r-1"), provider = strings.clone("claude"), msg_idx = 1}
	for i in 0 ..< n_questions {
		q := Agent_Question{header = strings.clone(fmt.tprintf("H%d", i)), question = strings.clone(fmt.tprintf("Q%d?", i)), multi_select = multi}
		for l in ([]string{"Red", "Blue", "Green"}) do append(&q.options, Agent_Question_Option{label = strings.clone(l), description = strings.clone("")})
		append(&th.pending_ask.questions, q)
	}
	return th
}

@(test)
test_ask_ui_select_flows :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_ask_ui / g_perm_ui are app-wide: test_answer_cards_keys_frames drives them too
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	th := ask_test_pending(false, 2)
	defer store_thread_destroy(&th)
	app := new(App_State)
	defer free(app)
	peer := ac_connect(&app.client) // answer_cards_tests.odin: an answer is sent before the card hides
	defer ac_disconnect(&app.client, peer)
	u := &g_ask_ui
	ask_ui_bind(u, th.id, &th.pending_ask)
	ask_ui_reset(u)
	p := &th.pending_ask

	// No answer yet: advancing is refused.
	testing.expect(t, !ask_ui_advance(app, &th, p))
	ask_ui_pick(app, &th, p, 1)
	testing.expect(t, u.advance_at > 0, "single select schedules the 200 ms advance")
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Blue")
	testing.expect(t, ask_ui_advance(app, &th, p))
	testing.expect_value(t, u.q_index, 1)

	// Free text replaces the picked options for that question.
	ask_ui_pick(app, &th, p, 0)
	delete(u.custom[1], runtime.heap_allocator())
	u.custom[1] = strings.clone("  Purple ", runtime.heap_allocator())
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[1], 1), "Purple")
	testing.expect(t, ask_ui_advance(app, &th, p))
	testing.expect(t, u.sent, "last question submits")

	// Same request: still sent; a new request resets.
	ask_ui_bind(u, th.id, p)
	testing.expect(t, u.sent)
	delete(p.id)
	p.id = strings.clone("r-2")
	ask_ui_bind(u, th.id, p)
	testing.expect(t, !u.sent && u.q_index == 0 && u.selected[0] == 0)
	ask_ui_reset(u)
	ask_ui_multi_select_and_layout(t, app)
}

@(private = "file")
ask_ui_multi_select_and_layout :: proc(t: ^testing.T, app: ^App_State) {
	th := ask_test_pending(true, 1)
	defer store_thread_destroy(&th)
	u := &g_ask_ui
	ask_ui_bind(u, th.id, &th.pending_ask)
	ask_ui_reset(u)
	p := &th.pending_ask
	ask_ui_pick(app, &th, p, 0)
	ask_ui_pick(app, &th, p, 2)
	testing.expect_value(t, u.advance_at, 0)
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Red, Green")
	ask_ui_pick(app, &th, p, 0)
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Green")

	// Multi-select shows the footer; three plain options are 3 rows.
	h_multi := ask_card_height(p, 600)
	p.questions[0].multi_select = false
	h_single := ask_card_height(p, 600)
	testing.expect(t, h_multi - h_single >= 36.0 && h_multi - h_single <= 48.0)
	testing.expect(t, h_single >= 3 * 40.0 + 40.0)

	// macOS sends printable digits as .Text events (no .Key_Down): '2' picks option 1 when empty.
	app.client.has_state = true
	app.active_agent = 0
	append(&app.client.state.threads, th)
	defer delete(app.client.state.threads) // th's owned fields are destroyed by store_thread_destroy above
	ask_ui_reset(u)
	ev_digit := Event{kind = .Text, text_len = 1}
	ev_digit.text[0] = '2'
	testing.expect(t, ask_ui_handle_text(app, ev_digit))
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Blue")
	// Once composer has text, digits pass through to the composer instead of picking.
	ask_ui_reset(u)
	field_append_text(&app.composer_field, "hi", false)
	testing.expect(t, !ask_ui_handle_text(app, ev_digit))
	field_clear(&app.composer_field)

	m: Store_Message
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), f32(0))
	append(&m.asked, Message_Ask_Answer{header = strings.clone("Color"), question = strings.clone("Q?"), answer = strings.clone("Green")})
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), ASK_ROW_H + 8.0)
	store_message_destroy(&m)
	ask_ui_reset(u)
}

// Going back shows a typed answer in the composer; text not sent stays with its question; a pick or
// an emptied composer replaces the answer; the text leaves with the card and stays out of the draft.
@(test)
test_ask_ui_back_shows_typed_answer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	th := ask_test_pending(false, 3)
	defer store_thread_destroy(&th)
	app := new(App_State)
	defer free(app)
	peer := ac_connect(&app.client)
	defer ac_disconnect(&app.client, peer)
	app.client.has_state = true
	app.active_agent = 0
	append(&app.client.state.threads, th)
	defer delete(app.client.state.threads)
	app.thread_drafts.bound = td_key_make(th.id) // the composer holds this chat's words
	u := &g_ask_ui
	ask_ui_reset(u)
	defer ask_ui_reset(u)
	live, p := ask_ui_pending(app)
	if !testing.expect(t, p != nil) do return
	f := &app.composer_field
	defer field_clear(f)
	back :: proc(app: ^App_State) {_ = ask_ui_handle_key(app, Event{kind = .Key_Down, key = .Left})}

	testing.expect(t, ask_ui_intercept_submit(app, "Purple"))
	testing.expect_value(t, u.q_index, 1)
	testing.expect_value(t, field_str(f), "")
	back(app)
	testing.expect_value(t, u.q_index, 0)
	testing.expect_value(t, field_str(f), "Purple")
	testing.expect_value(t, f.cursor_active ? f.cursor : f.len, f.len) // caret at the end
	testing.expect(t, ask_ui_intercept_submit(app, field_str(f))) // unchanged: kept
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Purple")

	// Not sent: kept with question 1, not given to question 0.
	field_append_text(f, "Te")
	ask_ui_goto(app, live, p, 0)
	testing.expect_value(t, field_str(f), "Purple")
	field_clear(f)
	_, _ = ask_ui_pending(app) // emptied: the typed answer is withdrawn
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "")
	testing.expect(t, !ask_ui_advance(app, live, p))
	ask_ui_pick(app, live, p, 2)
	testing.expect(t, ask_ui_advance(app, live, p))
	testing.expect_value(t, field_str(f), "Te")
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[1], 1), "")
	testing.expect(t, ask_ui_intercept_submit(app, "Teal"))

	// A pick replaces a typed answer and takes it out of the composer.
	ask_ui_goto(app, live, p, 1)
	testing.expect_value(t, field_str(f), "Teal")
	testing.expect(t, ask_ui_holds_composer(app, th.id), "the chat's draft leaves it out")
	ask_ui_pick(app, live, p, 0)
	testing.expect_value(t, field_str(f), "")
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[1], 1), "Red")

	// Withdrawn while shown: the text goes with it.
	ask_ui_goto(app, live, p, 2)
	field_append_text(f, "Gold")
	ask_ui_goto(app, live, p, 1)
	ask_ui_goto(app, live, p, 2)
	testing.expect_value(t, field_str(f), "Gold")
	app.client.state.threads[0].pending_ask.questions = {} // th still owns them
	_, gone := ask_ui_pending(app)
	testing.expect(t, gone == nil)
	testing.expect_value(t, field_str(f), "")
	app.client.state.threads[0].pending_ask.questions = th.pending_ask.questions
}

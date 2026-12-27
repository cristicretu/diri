package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── Prompt stash ─────────────────────────────────────────────────────────────
//
// Saves an unfinished composer draft (typed text, attachments, reply/quote cards, large pasted-text
// chips, secrets, and inline @thread/@project/#PR context chips) so the user can switch thoughts and
// restore it later. Persisted in ~/.diri-odin/prompt-stash.json (app-side; never daemon state.json).
//
// Prompt_Stash_Entry is everything the message box can hold. Whatever takes a draft out of the box
// and brings it back (this, thread_drafts.odin, message_actions.odin) goes through it, so something new
// the box can hold is added here and nowhere else. Secrets stay in memory: a quit drops them.
//
// UI stays quiet: nothing renders in the composer footer when both the draft and stash are empty,
// and a count never shows "(0)".

STASH_CAP          :: 20
STASH_POPOVER_ROWS :: 8

STASH_SHORTCUT_LABEL :: "⇧⌘S" when ODIN_OS == .Darwin else "Ctrl+Shift+S"

Stash_Quote :: struct {
	text:      string,
	who:       string,
	prefix:    string, // the line it leads with when sent (a diff comment's file:line)
	selection: bool,
	n:         int, // its "[Quote N]" in the text; 0: the text has none, it goes first
}

Stash_Context :: struct {
	kind:        Context_Chip_Kind,
	token:       string,
	label:       string,
	session_id:  string,
	folder_path: string,
	pr_number:   int,
	pr_title:    string,
	pr_branch:   string,
	pr_url:      string,
	pr_state:    Pr_State,
	forge_kind:  Forge_Link_Kind,
	ref_host:    string,
	ref_scope:   string,
	ref_key:     string,
	ref_status:  string,
}

Prompt_Stash_Entry :: struct {
	id:         string,
	created_at: i64,
	text:       string, // attachments as "[Image N]", quotes as "[Quote N]"
	atts:       [dynamic]string, // attachment paths
	quotes:     [dynamic]Stash_Quote,
	pastes:     [dynamic]string,
	contexts:   [dynamic]Stash_Context,
	secrets:    [dynamic]Composer_Secret_Chip, // never written to disk
}

Prompt_Stash_State :: struct {
	entries:       [dynamic]Prompt_Stash_Entry,
	loaded:        bool,
	seq:           u64,
	// Footer & popover UI state
	open:          bool,
	selected:      int,
	btn_r:         Rect,
	popover_r:     Rect,
	stash_now_r:   Rect,
	row_rects:     [STASH_POPOVER_ROWS]Rect,
	del_rects:     [STASH_POPOVER_ROWS]Rect,
	row_entry_idx: [STASH_POPOVER_ROWS]int,
	row_count:     int,
	open_sp:       Spring,
	hover:         Fluid_Hover,
}

g_stash: Prompt_Stash_State

// ── Lifecycle & helpers ──────────────────────────────────────────────────────

stash_entry_free :: proc(e: ^Prompt_Stash_Entry) {
	h := runtime.heap_allocator()
	delete(e.id, h)
	delete(e.text, h)
	for a in e.atts do delete(a, h)
	delete(e.atts)
	for &s in e.secrets do secret_chip_free(&s, h)
	delete(e.secrets)
	for &q in e.quotes {
		delete(q.text, h)
		delete(q.who, h)
		delete(q.prefix, h)
	}
	delete(e.quotes)
	for p in e.pastes do delete(p, h)
	delete(e.pastes)
	for &c in e.contexts {
		delete(c.token, h)
		delete(c.label, h)
		delete(c.session_id, h)
		delete(c.folder_path, h)
		delete(c.pr_title, h)
		delete(c.pr_branch, h)
		delete(c.pr_url, h)
		delete(c.ref_host, h)
		delete(c.ref_scope, h)
		delete(c.ref_key, h)
		delete(c.ref_status, h)
	}
	delete(e.contexts)
	e^ = {}
}

prompt_stash_clear_memory :: proc() {
	for &e in g_stash.entries do stash_entry_free(&e)
	delete(g_stash.entries)
	g_stash.entries = nil
	g_stash.open = false
	g_stash.selected = 0
	g_stash.row_count = 0
	g_stash.btn_r = {}
	g_stash.popover_r = {}
	g_stash.open_sp.target = 0
}

// Resets loaded flag + memory for isolated scratch-HOME tests.
prompt_stash_reset_for_tests :: proc() {
	prompt_stash_clear_memory()
	g_stash.loaded = false
	g_stash.seq = 0
}

prompt_stash_file_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/prompt-stash.json", diri_data_dir(context.temp_allocator), allocator = allocator)
}

prompt_stash_ensure_loaded :: proc() {
	if g_stash.loaded do return
	g_stash.loaded = true
	path := prompt_stash_file_path()
	raw, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return
	prompt_stash_parse(string(raw), &g_stash.entries)
}

prompt_stash_count :: proc() -> int {
	prompt_stash_ensure_loaded()
	return len(g_stash.entries)
}

composer_has_stashable_draft :: proc(app: ^App_State) -> bool {
	if app == nil do return false
	// trim_left_space stops at the first non-whitespace rune (O(1) on non-blank drafts vs O(N) trim_right_space).
	if len(strings.trim_left_space(field_str(&app.composer_field))) > 0 do return true
	return len(app.composer_attachments) > 0 || g_cq.n > 0 || g_paste_chips.n > 0 || g_ctx_chips.n > 0 || g_secret_chips.n > 0
}

stash_entry_empty :: proc(e: ^Prompt_Stash_Entry) -> bool {
	return !stash_entry_on_disk(e) && len(e.secrets) == 0
}

// Something is left of it without its secrets.
stash_entry_on_disk :: proc(e: ^Prompt_Stash_Entry) -> bool {
	return len(strings.trim_space(e.text)) > 0 || len(e.atts) > 0 || len(e.quotes) > 0 || len(e.pastes) > 0 || len(e.contexts) > 0
}

// ── JSON serialization (pure; tested) ────────────────────────────────────────

// A draft's attachments, quotes, pasted text and context chips, as
// `,"attachments":[…],"quotes":[…],"pastes":[…],"contexts":[…]` (each only when there is one). Shared with thread_drafts.odin.
stash_parts_write :: proc(sb: ^strings.Builder, e: ^Prompt_Stash_Entry, pastes := true) {
	if len(e.atts) > 0 {
		strings.write_string(sb, `,"attachments":[`)
		for a, i in e.atts {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, a)
		}
		strings.write_byte(sb, ']')
	}
	if len(e.quotes) > 0 {
		strings.write_string(sb, `,"quotes":[`)
		for &q, qi in e.quotes {
			if qi > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"text":`)
			json_write_str(sb, q.text)
			strings.write_string(sb, `,"who":`)
			json_write_str(sb, q.who)
			if len(q.prefix) > 0 {
				strings.write_string(sb, `,"prefix":`)
				json_write_str(sb, q.prefix)
			}
			if q.n > 0 do fmt.sbprintf(sb, `,"n":%d`, q.n)
			strings.write_string(sb, q.selection ? `,"selection":true}` : `,"selection":false}`)
		}
		strings.write_byte(sb, ']')
	}
	if pastes && len(e.pastes) > 0 {
		strings.write_string(sb, `,"pastes":[`)
		for p, pi in e.pastes {
			if pi > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, p)
		}
		strings.write_byte(sb, ']')
	}
	if len(e.contexts) > 0 {
		strings.write_string(sb, `,"contexts":[`)
		for &c, ci in e.contexts {
			if ci > 0 do strings.write_byte(sb, ',')
			k := "thread"
			switch c.kind {
			case .Thread:  k = "thread"
			case .Project: k = "project"
			case .PR:      k = "pr"
			case .Issue:   k = "issue"
			}
			strings.write_string(sb, `{"kind":`)
			json_write_str(sb, k)
			strings.write_string(sb, `,"token":`)
			json_write_str(sb, c.token)
			strings.write_string(sb, `,"label":`)
			json_write_str(sb, c.label)
			if len(c.session_id) > 0 {
				strings.write_string(sb, `,"session_id":`)
				json_write_str(sb, c.session_id)
			}
			if len(c.folder_path) > 0 {
				strings.write_string(sb, `,"folder_path":`)
				json_write_str(sb, c.folder_path)
			}
			if c.pr_number > 0 {
				fmt.sbprintf(sb, `,"pr_number":%d`, c.pr_number)
			}
			if len(c.pr_title) > 0 {
				strings.write_string(sb, `,"pr_title":`)
				json_write_str(sb, c.pr_title)
			}
			if len(c.pr_branch) > 0 {
				strings.write_string(sb, `,"pr_branch":`)
				json_write_str(sb, c.pr_branch)
			}
			if len(c.pr_url) > 0 {
				strings.write_string(sb, `,"pr_url":`)
				json_write_str(sb, c.pr_url)
			}
			if c.pr_state != .Unknown {
				strings.write_string(sb, `,"pr_state":`)
				json_write_str(sb, pr_state_wire(c.pr_state))
			}
			if c.forge_kind != .Unknown {
				strings.write_string(sb, `,"forge_kind":`)
				json_write_str(sb, forge_link_kind_wire(c.forge_kind))
			}
			if len(c.ref_host) > 0 {
				strings.write_string(sb, `,"ref_host":`)
				json_write_str(sb, c.ref_host)
			}
			if len(c.ref_scope) > 0 {
				strings.write_string(sb, `,"ref_scope":`)
				json_write_str(sb, c.ref_scope)
			}
			if len(c.ref_key) > 0 {
				strings.write_string(sb, `,"ref_key":`)
				json_write_str(sb, c.ref_key)
			}
			if len(c.ref_status) > 0 {
				strings.write_string(sb, `,"ref_status":`)
				json_write_str(sb, c.ref_status)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, ']')
	}
}

prompt_stash_serialize :: proc(entries: []Prompt_Stash_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 1024, allocator)
	strings.write_string(&sb, `{"version":1,"entries":[`)
	n := 0
	for &e in entries {
		if !stash_entry_on_disk(&e) do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, e.id)
		fmt.sbprintf(&sb, `,"created_at":%d,"text":`, e.created_at)
		json_write_str(&sb, e.text)
		stash_parts_write(&sb, &e)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

stash_parts_read :: proc(o: json.Object, e: ^Prompt_Stash_Entry) {
	h := runtime.heap_allocator()
	e.quotes = make([dynamic]Stash_Quote, 0, 0, h)
	e.pastes = make([dynamic]string, 0, 0, h)
	e.contexts = make([dynamic]Stash_Context, 0, 0, h)
	e.atts = make([dynamic]string, 0, 0, h)
	if atts, aok := o["attachments"].(json.Array); aok {
		for av in atts do if p := json_val_str(av); len(p) > 0 do append(&e.atts, strings.clone(p, h))
	}
	if qa, qok := o["quotes"].(json.Array); qok {
		for qv in qa {
			qo, is_qo := qv.(json.Object)
			if !is_qo do continue
			append(&e.quotes, Stash_Quote{
				text      = strings.clone(json_obj_str(qo, "text", ""), h),
				prefix    = strings.clone(json_obj_str(qo, "prefix", ""), h),
				who       = strings.clone(json_obj_str(qo, "who", ""), h),
				selection = json_obj_bool(qo, "selection", false),
				n         = json_obj_int(qo, "n", 0),
			})
		}
	}
	if pa, pok := o["pastes"].(json.Array); pok {
		for pv in pa {
			ps, is_ps := pv.(json.String)
			if !is_ps || len(ps) == 0 do continue
			append(&e.pastes, strings.clone(ps, h))
		}
	}
	if ca, cok := o["contexts"].(json.Array); cok {
		for cv in ca {
			co, is_co := cv.(json.Object)
			if !is_co do continue
			ks := json_obj_str(co, "kind", "thread")
			k := Context_Chip_Kind.Thread
			if ks == "project" do k = .Project
			else if ks == "pr" do k = .PR
			else if ks == "issue" do k = .Issue
			tok := json_obj_str(co, "token", "")
			if len(tok) == 0 do continue
			append(&e.contexts, Stash_Context{
				kind        = k,
				token       = strings.clone(tok, h),
				label       = strings.clone(json_obj_str(co, "label", ""), h),
				session_id  = strings.clone(json_obj_str(co, "session_id", ""), h),
				folder_path = strings.clone(json_obj_str(co, "folder_path", ""), h),
				pr_number   = json_obj_int(co, "pr_number", 0),
				pr_title    = strings.clone(json_obj_str(co, "pr_title", ""), h),
				pr_branch   = strings.clone(json_obj_str(co, "pr_branch", ""), h),
				pr_url      = strings.clone(json_obj_str(co, "pr_url", ""), h),
				pr_state    = pr_state_parse(json_obj_str(co, "pr_state", "")),
				forge_kind  = forge_link_kind_parse(json_obj_str(co, "forge_kind", "")),
				ref_host    = strings.clone(json_obj_str(co, "ref_host", ""), h),
				ref_scope   = strings.clone(json_obj_str(co, "ref_scope", ""), h),
				ref_key     = strings.clone(json_obj_str(co, "ref_key", ""), h),
				ref_status  = strings.clone(json_obj_str(co, "ref_status", ""), h),
			})
		}
	}
}

prompt_stash_parse :: proc(raw: string, out: ^[dynamic]Prompt_Stash_Entry) {
	if len(raw) == 0 do return
	h := runtime.heap_allocator()
	if out^ == nil do out^ = make([dynamic]Prompt_Stash_Entry, 0, 8, h)
	val, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	arr, has_arr := root["entries"].(json.Array)
	if !has_arr do return

	for item in arr {
		if len(out^) >= STASH_CAP do break
		o, ok := item.(json.Object)
		if !ok do continue
		e := Prompt_Stash_Entry{
			id         = strings.clone(json_obj_str(o, "id", ""), h),
			created_at = i64(json_obj_int(o, "created_at", 0)),
			text       = strings.clone(json_obj_str(o, "text", ""), h),
		}
		stash_parts_read(o, &e)
		if stash_entry_empty(&e) {
			stash_entry_free(&e)
			continue
		}
		append(out, e)
	}
}

@(private = "file")
prompt_stash_persist :: proc() {
	dir := diri_data_dir(context.temp_allocator)
	if !os.exists(dir) do _ = os.make_directory(dir, {.Read_User, .Write_User, .Execute_User})
	path := prompt_stash_file_path()
	tmp := fmt.tprintf("%s.tmp", path)
	data := prompt_stash_serialize(g_stash.entries[:], context.temp_allocator)
	if os.write_entire_file(tmp, data, {.Read_User, .Write_User}) == nil {
		_ = os.rename(tmp, path)
	}
}

// ── Save / Restore / Delete ──────────────────────────────────────────────────

// Copies the composer's quotes, pasted text, secrets and context chips (those `txt` still names) into `e`.
stash_parts_capture :: proc(e: ^Prompt_Stash_Entry, txt: string, quotes := true, pastes := true) {
	h := runtime.heap_allocator()
	e.quotes = make([dynamic]Stash_Quote, 0, g_cq.n, h)
	e.pastes = make([dynamic]string, 0, g_paste_chips.n, h)
	e.contexts = make([dynamic]Stash_Context, 0, g_ctx_chips.n, h)
	if quotes do for i in 0 ..< g_cq.n {
		q := &g_cq.q[i]
		append(&e.quotes, Stash_Quote{
			text      = strings.clone(q.text, h),
			who       = strings.clone(q.who, h),
			prefix    = strings.clone(q.prefix, h),
			selection = q.selection,
			n         = composer_inline_num(q.key),
		})
	}
	if pastes do for i in 0 ..< g_paste_chips.n {
		append(&e.pastes, strings.clone(g_paste_chips.chips[i].text, h))
	}
	e.secrets = make([dynamic]Composer_Secret_Chip, 0, g_secret_chips.n, h)
	for i in 0 ..< g_secret_chips.n do append(&e.secrets, secret_chip_clone(&g_secret_chips.chips[i], h))
	for i in 0 ..< g_ctx_chips.n {
		c := &g_ctx_chips.chips[i]
		if len(txt) > 0 && !strings.contains(txt, c.token) do continue
		append(&e.contexts, Stash_Context{
			kind        = c.kind,
			token       = strings.clone(c.token, h),
			label       = strings.clone(c.label, h),
			session_id  = strings.clone(c.session_id, h),
			folder_path = strings.clone(c.folder_path, h),
			pr_number   = c.pr_number,
			pr_title    = strings.clone(c.pr_title, h),
			pr_branch   = strings.clone(c.pr_branch, h),
			pr_url      = strings.clone(c.pr_url, h),
			pr_state    = c.pr_state,
			forge_kind  = c.forge_kind,
			ref_host    = strings.clone(c.ref_host, h),
			ref_scope   = strings.clone(c.ref_scope, h),
			ref_key     = strings.clone(c.ref_key, h),
			ref_status  = strings.clone(c.ref_status, h),
		})
	}
}

@(private = "file")
stash_capture_composer :: proc(app: ^App_State) -> (entry: Prompt_Stash_Entry, ok: bool) {
	if !composer_has_stashable_draft(app) do return {}, false
	h := runtime.heap_allocator()
	composer_inline_sync(app)
	raw := field_str(&app.composer_field)
	g_stash.seq += 1
	now := diri_now_unix()
	entry = Prompt_Stash_Entry{
		id         = fmt.aprintf("st-%d-%d", now, g_stash.seq, allocator = h),
		created_at = now,
	}
	stash_text_capture(app, &entry, raw)
	stash_parts_capture(&entry, raw)
	return entry, true
}

// The composer's words, with a mark wherever an attachment or a quote is, and its attachments.
stash_text_capture :: proc(app: ^App_State, e: ^Prompt_Stash_Entry, raw: string) {
	h := runtime.heap_allocator()
	e.text = strings.clone(composer_inline_export(app, raw, .Mark), h)
	e.atts = make([dynamic]string, 0, len(app.composer_attachments), h)
	for a in app.composer_attachments do append(&e.atts, strings.clone(a, h))
}

// And back, into an empty composer. `stash_parts_apply` puts the rest there.
stash_text_apply :: proc(app: ^App_State, e: ^Prompt_Stash_Entry) {
	if len(e.atts) > 0 {
		quotes: u32
		for q in e.quotes do if q.n > 0 && q.n <= INLINE_QUOTE_MAX do quotes |= 1 << u32(q.n)
		composer_load_prompt(app, e.text, e.atts[:], len(e.quotes) > 0 ? quotes : nil) // none beside it: they are in the text
	} else if len(e.text) > 0 {
		_ = field_append_text(&app.composer_field, e.text, true)
	}
}

// Nothing left in the box.
composer_empty :: proc(app: ^App_State) {
	field_clear(&app.composer_field)
	composer_clear_attachments(app)
	composer_quotes_clear()
	composer_paste_clear()
	composer_secrets_clear()
	composer_context_clear()
}

@(private = "file")
stash_push_front :: proc(entry: Prompt_Stash_Entry) {
	if g_stash.entries == nil do g_stash.entries = make([dynamic]Prompt_Stash_Entry, 0, 8, runtime.heap_allocator())
	for len(g_stash.entries) >= STASH_CAP {
		last := pop(&g_stash.entries)
		stash_entry_free(&last)
	}
	inject_at(&g_stash.entries, 0, entry)
}

// Stashes the current composer draft, everything in it, and clears it.
prompt_stash_save :: proc(app: ^App_State) -> bool {
	prompt_stash_ensure_loaded()
	entry, ok := stash_capture_composer(app)
	if !ok do return false
	stash_push_front(entry)
	composer_empty(app)
	mention_popup_close(&app.mention_popup)
	g_stash.open = false
	g_stash.open_sp.target = 0
	prompt_stash_persist()
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// Puts `e`'s quotes, pasted text, secrets and context chips into the composer, which has its text already.
// `from`: byte offset where `e`'s text begins (non-zero when joining an existing draft).
stash_parts_apply :: proc(app: ^App_State, e: ^Prompt_Stash_Entry, from := 0) {
	if app == nil do return
	for &c in e.contexts {
		composer_context_add(Context_Chip{
			kind        = c.kind,
			token       = c.token,
			label       = c.label,
			session_id  = c.session_id,
			folder_path = c.folder_path,
			pr_number   = c.pr_number,
			pr_title    = c.pr_title,
			pr_branch   = c.pr_branch,
			pr_url      = c.pr_url,
			pr_state    = c.pr_state,
			forge_kind  = c.forge_kind,
			ref_host    = c.ref_host,
			ref_scope   = c.ref_scope,
			ref_key     = c.ref_key,
			ref_status  = c.ref_status,
		})
	}
	if len(e.quotes) > 0 {
		full := field_str(&app.composer_field)
		off := clamp(from, 0, len(full))
		head, tail := full[:off], full[off:]
		#reverse for &q in e.quotes { // those with no place end up first in `tail`, in order
			mark := inline_ref_text(.Quote, q.n)
			at := q.n > 0 ? strings.index(tail, mark) : -1
			key := composer_quote_new(q.text, q.who, q.selection, q.prefix)
			if key == 0 do continue
			b := inline_tok_bytes(key)
			if at >= 0 do tail = strings.concatenate({tail[:at], string(b[:]), tail[at + len(mark):]}, context.temp_allocator)
			else do tail = strings.concatenate({string(b[:]), tail}, context.temp_allocator)
		}
		txt := off > 0 ? strings.concatenate({head, tail}, context.temp_allocator) : tail
		composer_inline_set_text(app, txt)
		composer_inline_sync(app)
	}
	for p in e.pastes {
		_ = composer_paste_chip_add(p)
	}
	for &s in e.secrets do composer_secret_chip_put(&s)
}

// Restores stashed entry `idx` into the composer. If the composer currently holds an unsaved draft,
// that draft is stashed first so nothing is lost.
prompt_stash_restore :: proc(app: ^App_State, idx: int) -> bool {
	prompt_stash_ensure_loaded()
	if app == nil || idx < 0 || idx >= len(g_stash.entries) do return false

	// Take the target entry out first so its index doesn't shift if we preserve the current draft.
	target := g_stash.entries[idx]
	ordered_remove(&g_stash.entries, idx)

	if prev, has_prev := stash_capture_composer(app); has_prev {
		stash_push_front(prev)
	}

	composer_empty(app)
	ask_ui_composer_taken(app) // ask_ui.odin: an open question's card leaves it alone
	mention_popup_close(&app.mention_popup)

	stash_text_apply(app, &target)
	stash_parts_apply(app, &target)
	stash_entry_free(&target)

	g_stash.open = false
	g_stash.open_sp.target = 0
	prompt_stash_persist()
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

prompt_stash_delete :: proc(idx: int) -> bool {
	prompt_stash_ensure_loaded()
	if idx < 0 || idx >= len(g_stash.entries) do return false
	e := g_stash.entries[idx]
	ordered_remove(&g_stash.entries, idx)
	stash_entry_free(&e)
	if len(g_stash.entries) == 0 {
		g_stash.open = false
		g_stash.open_sp.target = 0
	} else {
		g_stash.selected = clamp(g_stash.selected, 0, len(g_stash.entries) - 1)
	}
	prompt_stash_persist()
	return true
}

prompt_stash_close :: proc() {
	g_stash.open = false
	g_stash.open_sp.target = 0
	g_stash.hover.opacity.target = 0
}

// ── Preview labels (plain sentence-case, anti-slop) ──────────────────────────

prompt_stash_entry_preview :: proc(e: ^Prompt_Stash_Entry, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(inline_drop_quote_marks(e.text, e.quotes[:]))
	if len(s) > 0 {
		if nl := strings.index_byte(s, '\n'); nl >= 0 do s = strings.trim_space(s[:nl])
		if len(s) > 0 do return strings.clone(s, allocator)
	}
	if len(e.pastes) > 0 {
		p := e.pastes[0]
		return paste_format_label(len(p), paste_count_lines(p), allocator)
	}
	if len(e.quotes) > 0 {
		qs := strings.trim_space(e.quotes[0].text)
		if nl := strings.index_byte(qs, '\n'); nl >= 0 do qs = strings.trim_space(qs[:nl])
		if len(qs) > 0 do return strings.clone(qs, allocator)
	}
	if len(e.contexts) > 0 do return strings.clone(e.contexts[0].label, allocator)
	if len(e.atts) > 0 do return strings.clone(att_base_name(e.atts[0]), allocator)
	if len(e.secrets) > 0 do return strings.clone(secret_chip_label(&e.secrets[0]), allocator)
	return strings.clone("Draft", allocator)
}

@(private = "file")
stash_entry_meta :: proc(e: ^Prompt_Stash_Entry, now: i64, allocator := context.temp_allocator) -> string {
	parts: [3]string
	np := 0
	if len(e.pastes) > 0 {
		parts[np] = len(e.pastes) == 1 ? "1 paste" : fmt.tprintf("%d pastes", len(e.pastes))
		np += 1
	}
	if len(e.quotes) > 0 {
		parts[np] = len(e.quotes) == 1 ? "1 quote" : fmt.tprintf("%d quotes", len(e.quotes))
		np += 1
	}
	if len(e.atts) > 0 {
		parts[np] = len(e.atts) == 1 ? "1 file" : fmt.tprintf("%d files", len(e.atts))
		np += 1
	}
	if np == 0 && e.created_at > 0 && now >= e.created_at {
		dt := now - e.created_at
		if dt < 60 {
			parts[np] = "now"
		} else if dt < 3600 {
			parts[np] = fmt.tprintf("%dm", dt / 60)
		} else if dt < 86400 {
			parts[np] = fmt.tprintf("%dh", dt / 3600)
		} else {
			parts[np] = fmt.tprintf("%dd", dt / 86400)
		}
		np += 1
	}
	if np == 0 do return ""
	if np == 1 do return strings.clone(parts[0], allocator)
	return fmt.aprintf("%s · %s", parts[0], parts[1], allocator = allocator)
}

// ── Footer button & compact popover ──────────────────────────────────────────

// Width needed in the composer footer (0 when nothing to stash and nothing stashed).
prompt_stash_footer_w :: proc(app: ^App_State) -> f32 {return prompt_stash_footer_w_for(composer_has_stashable_draft(app))}

prompt_stash_footer_w_for :: proc(has_draft: bool) -> f32 {
	cnt := prompt_stash_count()
	if cnt == 0 && !has_draft do return 0
	if cnt == 0 do return COMPOSER_META_H // single quiet icon button
	num_s := fmt.tprintf("%d", cnt)
	return 26.0 + measure_text(num_s, 11.5, .Tabular) + 8.0
}

prompt_stash_footer_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	g_stash.btn_r = {}
	if r.w <= 0 || r.h <= 0 do return
	cnt := prompt_stash_count()
	has_draft := composer_has_stashable_draft(app)
	if cnt == 0 && !has_draft do return
	g_stash.btn_r = r
	hov := !blocked && rect_contains(r, mx, my)
	skinned := prompt_stash_footer_key(dl, r, th, hov, g_stash.open)
	if !skinned && (hov || g_stash.open) do draw_rect(dl, r, g_stash.open ? th.active_fill : th.hover_fill, r.h * 0.5)
	col := (skinned || hov || g_stash.open) ? th.text : th.text_secondary
	prompt_stash_footer_mark(dl, r, col)
	if cnt == 0 {
		tip_hov(hov, r, tr(app.locale, .Stash_Draft), STASH_SHORTCUT_LABEL, 901)
	} else {
		tip_hov(hov && !g_stash.open, r, tr(app.locale, .Tip_Stashed_Prompts), STASH_SHORTCUT_LABEL, 902)
	}
}

// A keycap skin draws it as the key its neighbors are, in every pane's composer.
prompt_stash_footer_key :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hov, open: bool) -> bool {
	if theme_skin(th).button_style != .Keycap do return false
	return skin_draw_button(dl, rect_inset(r, 1.0), (r.h - 2.0) * 0.5, th, .Secondary, hov, open, -1.0)
}

prompt_stash_footer_mark :: proc(dl: ^Draw_List, r: Rect, col: Color) {
	mid_y := r.y + r.h * 0.5
	cnt := prompt_stash_count()
	if cnt == 0 {
		draw_ui_icon(dl, .Archive, r.x + r.w * 0.5, mid_y, 13.0, col)
		return
	}
	draw_ui_icon(dl, .Archive, r.x + 13.0, mid_y, 12.5, col)
	draw_text_centered_y(dl, fmt.tprintf("%d", cnt), r.x + 23.0, r, 11.5, col, .Tabular)
}

prompt_stash_draw_popover :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	prompt_stash_ensure_loaded()
	if g_stash.open && len(g_stash.entries) == 0 && !composer_has_stashable_draft(app) {
		prompt_stash_close()
	}
	g_stash.open_sp.target = g_stash.open ? 1.0 : 0.0
	anim = spring_step(&g_stash.open_sp, dt, 0.14)
	alpha := clamp(g_stash.open_sp.value, 0.0, 1.0)
	g_stash.row_count = 0
	g_stash.stash_now_r = {}
	if alpha < 0.02 {
		g_stash.popover_r = {}
		return anim
	}

	has_draft := composer_has_stashable_draft(app)
	vis_n := min(len(g_stash.entries), STASH_POPOVER_ROWS)
	row_h: f32 = 32.0
	pad: f32 = 6.0
	top_h: f32 = has_draft ? (row_h + 7.0) : 0.0
	pop_w := clamp(comp_r.w * 0.62, 260.0, 380.0)
	pop_h := pad * 2.0 + top_h + f32(vis_n) * row_h

	anchor_x := g_stash.btn_r.w > 0 ? (g_stash.btn_r.x + g_stash.btn_r.w - pop_w) : (comp_r.x + comp_r.w - pop_w)
	anchor_x = clamp(anchor_x, comp_r.x, comp_r.x + max(0, comp_r.w - pop_w))
	anchor_y := comp_r.y - pop_h - 8.0
	sr := rect_scale_center(Rect{anchor_x, anchor_y, pop_w, pop_h}, 0.96 + 0.04 * alpha)
	g_stash.popover_r = sr

	ps_glass := glass_enabled() && !glass_workspace_covered()
	ps_tok: Glass_Token
	if ps_glass {
		ps_tok = glass_surface_begin(dl, GLASS_ID_STASH, sr, 12.0, alpha = alpha)
	} else if !skin_draw_popover_box(dl, sr, th, 4, 12.0, alpha, 2) {
		sh_a := (th.dark ? f32(0.46) : f32(0.12)) * alpha
		draw_shadow(dl, sr, 12.0, 22.0, 8.0, Color{0, 0, 0, sh_a})
		bg := surface_color(th, 4); bg[3] *= alpha
		bdr := th.border_strong; bdr[3] *= alpha
		draw_rect(dl, sr, bg, 12.0, bdr, 1.0)
	}
	defer if ps_glass do glass_surface_end(dl, ps_tok)
	old := clip_push(dl, sr)
	defer dl.clip = old

	y := sr.y + pad
	hov_r: Rect
	has_hov := false
	if has_draft {
		ar := Rect{sr.x + pad, y, sr.w - pad * 2.0, row_h}
		g_stash.stash_now_r = ar
		if rect_contains(ar, mx, my) {
			hov_r = ar
			has_hov = true
		}
		y += row_h + 7.0
	}
	for i in 0 ..< vis_n {
		ir := Rect{sr.x + pad, y, sr.w - pad * 2.0, row_h}
		g_stash.row_rects[i] = ir
		g_stash.del_rects[i] = Rect{ir.x + ir.w - 24.0, ir.y + (ir.h - 20.0) * 0.5, 20.0, 20.0}
		g_stash.row_entry_idx[i] = i
		g_stash.row_count += 1
		if rect_contains(ir, mx, my) {
			hov_r = ir
			has_hov = true
		}
		y += row_h
	}
	if !has_hov && g_stash.selected >= 0 && g_stash.selected < vis_n {
		hov_r = g_stash.row_rects[g_stash.selected]
		has_hov = true
	}
	fluid_hover_target(&g_stash.hover, hov_r, has_hov)
	anim |= fluid_hover_step(&g_stash.hover, dt)
	hc := th.active_fill; hc[3] *= alpha
	draw_fluid_hover(dl, &g_stash.hover, hc, 8.0)

	tcol := th.text; tcol[3] *= alpha
	scol := th.text_muted; scol[3] *= alpha
	icol := th.text_secondary; icol[3] *= alpha

	if has_draft {
		ar := g_stash.stash_now_r
		mid := ar.y + ar.h * 0.5
		draw_ui_icon(dl, .Archive, ar.x + 15.0, mid, 12.5, icol)
		sc_w := measure_text(STASH_SHORTCUT_LABEL, 11.0, .Regular)
		draw_text_ellipsized(dl, tr(app.locale, .Stash_Current), ar.x + 30.0, ar, max(40.0, ar.w - 42.0 - sc_w), 12.5, tcol, .Medium)
		draw_text_centered_y(dl, STASH_SHORTCUT_LABEL, ar.x + ar.w - 10.0 - sc_w, ar, 11.0, scol, .Regular)
		div := th.border; div[3] *= alpha
		draw_rect(dl, Rect{sr.x + 10.0, ar.y + ar.h + 3.0, sr.w - 20.0, 1.0}, div)
	}

	now := diri_now_unix()
	for i in 0 ..< g_stash.row_count {
		ir := g_stash.row_rects[i]
		dr := g_stash.del_rects[i]
		e := &g_stash.entries[g_stash.row_entry_idx[i]]
		row_hov := rect_contains(ir, mx, my)
		prev := prompt_stash_entry_preview(e)
		if row_hov {
			draw_text_ellipsized(dl, prev, ir.x + 10.0, ir, max(40.0, ir.w - 38.0), 12.5, tcol, .Regular)
			dh := rect_contains(dr, mx, my)
			if dh do draw_rect(dl, dr, th.hover_fill, 6.0)
			draw_ui_icon(dl, .X_Close, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 10.0, dh ? tcol : scol)
		} else {
			meta := stash_entry_meta(e, now)
			mw := len(meta) > 0 ? min(measure_text(meta, 11.0, .Regular), ir.w * 0.32) : 0
			draw_text_ellipsized(dl, prev, ir.x + 10.0, ir, max(40.0, ir.w - 20.0 - (mw > 0 ? mw + 8.0 : 0.0)), 12.5, tcol, .Regular)
			if mw > 0 do draw_text_ellipsized(dl, meta, ir.x + ir.w - 10.0 - mw, ir, mw + 1.0, 11.0, scol, .Regular)
		}
	}
	return anim
}

// A press while the popover is open (layers.odin). Outside it closes; false lets the press go on.
prompt_stash_popover_press :: proc(app: ^App_State, x, y: f32) -> bool {
	if !rect_contains(g_stash.popover_r, x, y) {
		on_btn := g_stash.btn_r.w > 0 && rect_contains(g_stash.btn_r, x, y)
		prompt_stash_close()
		return on_btn
	}
	if g_stash.stash_now_r.w > 0 && rect_contains(g_stash.stash_now_r, x, y) {
		_ = prompt_stash_save(app)
		return true
	}
	for i in 0 ..< g_stash.row_count {
		if rect_contains(g_stash.del_rects[i], x, y) {
			_ = prompt_stash_delete(g_stash.row_entry_idx[i])
			return true
		}
		if rect_contains(g_stash.row_rects[i], x, y) {
			_ = prompt_stash_restore(app, g_stash.row_entry_idx[i])
			return true
		}
	}
	return true
}

// The footer button.
prompt_stash_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_stash.btn_r.w > 0 && rect_contains(g_stash.btn_r, x, y) {
		cnt := prompt_stash_count()
		if cnt == 0 {
			_ = prompt_stash_save(app)
		} else {
			g_stash.open = true
			g_stash.selected = 0
			g_stash.open_sp.target = 1.0
		}
		return true
	}
	return false
}

// Keys while the popover is open (layers.odin).
prompt_stash_popover_key :: proc(app: ^App_State, ev: Event) -> bool {
	#partial switch ev.key {
	case .Escape:
		prompt_stash_close()
		return true
	case .Up:
		if g_stash.row_count > 0 do g_stash.selected = (g_stash.selected + g_stash.row_count - 1) % g_stash.row_count
		return true
	case .Down:
		if g_stash.row_count > 0 do g_stash.selected = (g_stash.selected + 1) % g_stash.row_count
		return true
	case .Enter, .Tab:
		if g_stash.selected >= 0 && g_stash.selected < g_stash.row_count {
			return prompt_stash_restore(app, g_stash.row_entry_idx[g_stash.selected])
		}
		prompt_stash_close()
		return true
	}
	return false
}

// ⌘⇧S / Ctrl+Shift+S.
prompt_stash_handle_key :: proc(app: ^App_State, ev: Event, composer_active: bool) -> bool {
	if ev.kind != .Key_Down || g_stash.open do return false
	if composer_active && ev.key == .S && (ev.mods & MOD_CMD) != 0 && (ev.mods & MOD_SHIFT) != 0 && (ev.mods & (MOD_CTRL | MOD_ALT)) == 0 {
		if composer_has_stashable_draft(app) {
			return prompt_stash_save(app)
		}
		if prompt_stash_count() > 0 {
			g_stash.open = true
			g_stash.selected = 0
			g_stash.open_sp.target = 1.0
			return true
		}
	}
	return false
}

// ── Command palette integration ──────────────────────────────────────────────

prompt_stash_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	if composer_has_stashable_draft(app) {
		lbl := tr(app.locale, .Stash_Draft)
		if contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Stash_Draft, agent_idx = -1, label = lbl, shortcut = STASH_SHORTCUT_LABEL}
			n += 1
		}
	}
	if prompt_stash_count() > 0 {
		lbl := tr(app.locale, .Stash_Restore)
		if contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Restore_Stash, agent_idx = -1, label = lbl}
			n += 1
		}
	}
	return n
}

prompt_stash_cmd_execute :: proc(app: ^App_State, kind: Cmd_Item_Kind) {
	#partial switch kind {
	case .Stash_Draft:
		_ = prompt_stash_save(app)
	case .Restore_Stash:
		cnt := prompt_stash_count()
		if cnt == 1 {
			_ = prompt_stash_restore(app, 0)
		} else if cnt > 1 {
			g_stash.open = true
			g_stash.selected = 0
			g_stash.open_sp.target = 1.0
		}
	}
}

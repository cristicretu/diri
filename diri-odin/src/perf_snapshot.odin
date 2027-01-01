package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

// ── What a performance snapshot holds ────────────────────────────────────────
// A chat with a late frame, and the sidebar around it, as `--perf-replay` can load them. The fields
// that decide the drawing are copied one by one, so a field added to a thread later stays out until
// someone adds it here. The main thread only copies; the writer thread puts stand-ins in place of
// every text (perf_standin.odin) and writes the file, so what the person wrote never reaches the disk.

PERF_SNAP_CHAT_ID :: "t-chat" // the chat with the late frame, in its record and in its snapshot
PERF_SNAP_REL :: "snap/v2-%016x.json"

Perf_Capture :: struct {
	arena:  virtual.Arena,
	state:  Store_State,
	texts:  [dynamic]Perf_Capture_Text,
	bytes:  int,
	hidden: bool, // texts are stand-ins now
}

Perf_Capture_Text :: struct {
	buf:  []u8,
	kind: Standin_Kind,
}

perf_capture_free :: proc(c: ^Perf_Capture) {
	if c == nil do return
	virtual.arena_destroy(&c.arena)
	free(c, runtime.heap_allocator())
}

perf_capture_json :: proc(c: ^Perf_Capture, allocator := context.temp_allocator) -> string {
	if !c.hidden {
		for t in c.texts do standin_text(t.buf, t.kind)
		c.hidden = true
	}
	sb := strings.builder_make(0, c.bytes + c.bytes / 4 + 4096, allocator)
	store_state_write_json(&sb, &c.state, false)
	return strings.to_string(sb)
}

@(private = "file")
Copier :: struct {
	c:        ^Perf_Capture,
	index:    map[string]int, // thread ids, in the real state
	chat:     int,
	model:    string, // the last one looked up, and what may be kept of it
	model_as: string,
}

// The only way a text gets in.
@(private = "file")
cp_text :: proc(cp: ^Copier, s: string, kind: Standin_Kind = .Text) -> string {
	if len(s) == 0 do return ""
	buf := make([]u8, len(s))
	copy(buf, s)
	append(&cp.c.texts, Perf_Capture_Text{buf, kind})
	cp.c.bytes += len(s)
	return string(buf)
}

@(private = "file")
cp_id :: proc(cp: ^Copier, id: string) -> string {
	if len(id) == 0 do return ""
	i, ok := cp.index[id]
	if !ok do return "t-gone"
	return i == cp.chat ? PERF_SNAP_CHAT_ID : fmt.aprintf("t-%06d", i)
}

// A model of the big providers by its own name. A person's own agent or model is only its provider.
@(private = "file")
cp_model :: proc(cp: ^Copier, id: string) -> string {
	if len(id) == 0 || id == "user" do return len(id) == 0 ? "" : "user"
	if id != cp.model {
		cp.model = id
		cp.model_as = ""
		for m in model_catalog_slice() {
			if m.id == id && m.provider != .Acp { cp.model_as = strings.clone(m.id); break }
		}
	}
	return cp.model_as
}

@(private = "file")
cp_message :: proc(cp: ^Copier, m: ^Store_Message) -> Store_Message {
	out := Store_Message{
		from_user   = m.from_user,
		model_id    = cp_model(cp, m.model_id),
		text        = cp_text(cp, m.text),
		att_refs    = m.att_refs,
		started_at  = m.started_at,
		worked_secs = m.worked_secs,
	}
	if len(m.steps) > 0 {
		out.steps = make([dynamic]string, 0, len(m.steps))
		out.step_meta = make([dynamic]Step_Meta, 0, len(m.steps))
		for s, i in m.steps {
			append(&out.steps, cp_text(cp, s))
			append(&out.step_meta, step_meta_at(m.steps[:], m.step_meta[:], i)) // a stand-in label no longer says its kind
		}
	}
	if len(m.attachments) > 0 {
		out.attachments = make([dynamic]string, 0, len(m.attachments))
		for a in m.attachments do append(&out.attachments, cp_text(cp, a, .Path))
	}
	if len(m.asked) > 0 {
		out.asked = make([dynamic]Message_Ask_Answer, 0, len(m.asked))
		for a in m.asked {
			atts: [dynamic]string
			if len(a.attachments) > 0 {
				atts = make([dynamic]string, 0, len(a.attachments))
				for p in a.attachments do append(&atts, cp_text(cp, p, .Path))
			}
			append(&out.asked, Message_Ask_Answer{
				header      = cp_text(cp, a.header),
				question    = cp_text(cp, a.question),
				answer      = cp_text(cp, a.answer),
				attachments = atts,
				denied      = a.denied,
				approval    = a.approval,
				step        = a.step,
			})
		}
	}
	if message_has_mention(m) {
		n := &m.mention
		out.mention = {
			sender_model_id  = cp_model(cp, n.sender_model_id),
			target_model_id  = cp_model(cp, n.target_model_id),
			reply_to_sender  = cp_text(cp, n.reply_to_sender),
			reply_to_preview = cp_text(cp, n.reply_to_preview),
			child_thread_id  = cp_id(cp, n.child_thread_id),
			parent_thread_id = cp_id(cp, n.parent_thread_id),
			is_cross_agent   = n.is_cross_agent,
			pending          = n.pending,
			failed           = n.failed,
			error_text       = cp_text(cp, n.error_text),
			relay            = n.relay,
			agent_only       = n.agent_only,
			direct           = n.direct,
			taken            = n.taken,
		}
	}
	return out
}

@(private = "file")
cp_thread :: proc(cp: ^Copier, t: ^Store_Thread, i: int) -> Store_Thread {
	out := Store_Thread{
		id                      = cp_id(cp, t.id),
		parent_id               = cp_id(cp, t.parent_id),
		kind                    = t.kind,
		group_idx               = t.group_idx,
		title                   = cp_text(cp, t.title),
		cwd                     = t.group_idx >= 0 ? fmt.aprintf("/project-%d", t.group_idx) : "/no-project",
		model_id                = cp_model(cp, t.model_id),
		last_provider           = t.last_provider,
		pinned                  = t.pinned,
		archived                = t.archived,
		named                   = t.named,
		last_error              = cp_text(cp, t.last_error),
		updated_at              = t.updated_at,
		parent_synced_msg_count = t.parent_synced_msg_count,
		tainted                 = t.tainted,
		ctx_used_tokens         = t.ctx_used_tokens,
		ctx_window_tokens       = t.ctx_window_tokens,
		ctx_model               = cp_model(cp, t.ctx_model),
		closed_bg               = t.closed_bg,
		stopped                 = t.stopped,
		perm_mode               = t.perm_mode,
	}
	if i != cp.chat do return out
	out.messages = make([dynamic]Store_Message, 0, len(t.messages))
	for &m in t.messages do append(&out.messages, cp_message(cp, &m))
	if len(t.queued) > 0 {
		out.queued = make([dynamic]Queued_Message, 0, len(t.queued))
		for &q, qi in t.queued {
			append(&out.queued, Queued_Message{
				id        = fmt.aprintf("q-%d", qi),
				prompt    = cp_text(cp, q.prompt),
				model_id  = cp_model(cp, q.model_id),
				queued_at = q.queued_at,
				steer     = q.steer,
			})
		}
	}
	return out
}

// Main thread, inside a late frame: copies only.
perf_capture :: proc(st: ^Store_State, chat: int) -> ^Perf_Capture {
	c := new(Perf_Capture, runtime.heap_allocator())
	if virtual.arena_init_growing(&c.arena) != nil {
		free(c, runtime.heap_allocator())
		return nil
	}
	cp := Copier{c = c, index = store_thread_index(st), chat = chat}
	context.allocator = virtual.arena_allocator(&c.arena)
	c.texts = make([dynamic]Perf_Capture_Text, 0, 1024)
	p := &st.prefs
	c.state.prefs = {
		onboarding_completed = true,
		dark_mode        = p.dark_mode,
		theme_preset     = p.theme_preset,
		theme_auto       = p.theme_auto,
		tint_surfaces    = p.tint_surfaces,
		full_width       = p.full_width,
		ui_zoom          = p.ui_zoom,
		sidebar_side     = p.sidebar_side,
		sidebar_width    = p.sidebar_width,
		size_tier        = p.size_tier,
		locale           = p.locale,
		working_mark     = p.working_mark,
		term_font_pt     = p.term_font_pt,
		term_font_family = strings.clone(p.term_font_family), // fonts decide every width
		code_font_family = strings.clone(p.code_font_family),
		chat_text_size   = p.chat_text_size,
		last_active_thread_id = PERF_SNAP_CHAT_ID,
	}
	c.state.groups = make([dynamic]Store_Group, 0, len(st.groups))
	for &g, i in st.groups {
		append(&c.state.groups, Store_Group{name = cp_text(&cp, g.name), path = fmt.aprintf("/project-%d", i), perm_mode = g.perm_mode})
	}
	c.state.threads = make([dynamic]Store_Thread, 0, len(st.threads))
	for &t, i in st.threads do append(&c.state.threads, cp_thread(&cp, &t, i))
	return c
}

package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

Agent_Provider :: enum {
	Claude,
	Codex,
	Gemini,
}

Model_Spec :: struct {
	id:       string,
	label:    string,
	short:    string,
	provider: Agent_Provider,
	logo_id:  i32, // 0=Claude, 1=Codex, 3=Gemini
}

MAX_MODELS :: 24

Model_Str_Storage :: struct {
	id:    [64]u8,
	label: [64]u8,
	short: [48]u8,
}

g_model_catalog:       [MAX_MODELS]Model_Spec
g_model_storage:       [MAX_MODELS]Model_Str_Storage
g_model_catalog_count: int
g_model_catalog_ready: bool
g_model_catalog_mu:    sync.Mutex

DEFAULT_MODEL_ID :: "claude-haiku-4-5"

model_catalog_push_unique :: proc(id, label, short: string, provider: Agent_Provider, logo_id: i32) {
	if len(id) == 0 || g_model_catalog_count >= MAX_MODELS do return
	for i in 0 ..< g_model_catalog_count {
		if g_model_catalog[i].id == id do return
	}
	idx := g_model_catalog_count
	st := &g_model_storage[idx]
	in_n := min(len(id), len(st.id))
	copy(st.id[:in_n], id[:in_n])

	lbl := len(label) > 0 ? label : id
	ln := min(len(lbl), len(st.label))
	copy(st.label[:ln], lbl[:ln])

	sh := len(short) > 0 ? short : lbl
	sn := min(len(sh), len(st.short))
	copy(st.short[:sn], sh[:sn])

	g_model_catalog[idx] = Model_Spec{
		id       = string(st.id[:in_n]),
		label    = string(st.label[:ln]),
		short    = string(st.short[:sn]),
		provider = provider,
		logo_id  = logo_id,
	}
	g_model_catalog_count += 1
}

model_short_name :: proc(label: string) -> string {
	if strings.has_prefix(label, "Claude ") do return label[7:]
	if strings.has_prefix(label, "Gemini ") do return label[7:]
	return label
}

models_try_load_codex_cache :: proc(home: string) -> int {
	path := fmt.tprintf("%s/.codex/models_cache.json", home)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return 0
	val, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return 0
	root, is_obj := val.(json.Object)
	if !is_obj do return 0
	mv, has_m := root["models"]
	if !has_m do return 0
	marr, is_arr := mv.(json.Array)
	if !is_arr do return 0

	added := 0
	for item in marr {
		if added >= 5 do break
		mobj, is_o := item.(json.Object)
		if !is_o do continue
		vis := json_obj_str(mobj, "visibility", "list")
		if vis != "list" do continue
		slug := json_obj_str(mobj, "slug", "")
		name := json_obj_str(mobj, "display_name", slug)
		if len(slug) == 0 do continue
		model_catalog_push_unique(slug, name, name, .Codex, 1)
		added += 1
	}
	return added
}

models_try_load_t3_manifest :: proc(home: string, prov_key: string, prov: Agent_Provider, logo_id: i32, limit: int) -> int {
	path := fmt.tprintf("%s/.t3/userdata/model-manifest.json", home)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return 0
	val, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return 0
	root, is_obj := val.(json.Object)
	if !is_obj do return 0
	man_v, has_man := root["manifest"]
	if !has_man do return 0
	man, is_man := man_v.(json.Object)
	if !is_man do return 0
	provs_v, has_provs := man["providers"]
	if !has_provs do return 0
	provs, is_provs := provs_v.(json.Object)
	if !is_provs do return 0
	pv, has_p := provs[prov_key]
	if !has_p do return 0
	pobj, is_po := pv.(json.Object)
	if !is_po do return 0
	mv, has_m := pobj["models"]
	if !has_m do return 0
	marr, is_arr := mv.(json.Array)
	if !is_arr do return 0

	added := 0
	for item in marr {
		if added >= limit do break
		mobj, is_o := item.(json.Object)
		if !is_o do continue
		if json_obj_str(mobj, "status", "") != "current" do continue
		slug := json_obj_str(mobj, "slug", "")
		name := json_obj_str(mobj, "name", slug)
		if len(slug) == 0 do continue
		// Skip effort-suffixed sub-variants in the top-level picker to keep list crisp
		if strings.has_suffix(slug, "-high") || strings.has_suffix(slug, "-medium") || strings.has_suffix(slug, "-low") {
			continue
		}
		model_catalog_push_unique(slug, name, model_short_name(name), prov, logo_id)
		added += 1
	}
	return added
}

models_ensure_catalog :: proc() {
	if sync.atomic_load(&g_model_catalog_ready) do return
	sync.mutex_lock(&g_model_catalog_mu)
	defer sync.mutex_unlock(&g_model_catalog_mu)
	if g_model_catalog_ready do return
	g_model_catalog_count = 0

	home, _ := os.lookup_env("HOME", context.temp_allocator)

	// 1. Claude models (live manifest -> current versioned defaults, always keeping Haiku 4.5 fast option)
	c_added := len(home) > 0 ? models_try_load_t3_manifest(home, "claudeAgent", .Claude, 0, 5) : 0
	if c_added == 0 {
		model_catalog_push_unique("claude-opus-5-5", "Claude Opus 5.5", "Opus 5.5", .Claude, 0)
		model_catalog_push_unique("claude-sonnet-5-5", "Claude Sonnet 5.5", "Sonnet 5.5", .Claude, 0)
		model_catalog_push_unique("claude-fable-5-2", "Claude Fable 5.2", "Fable 5.2", .Claude, 0)
		model_catalog_push_unique("claude-haiku-5-5", "Claude Haiku 5.5", "Haiku 5.5", .Claude, 0)
	}
	model_catalog_push_unique("claude-haiku-4-5", "Claude Haiku 4.5", "Haiku 4.5", .Claude, 0)

	// 2. Codex / OpenAI GPT models (live ~/.codex/models_cache.json -> versioned defaults)
	x_added := len(home) > 0 ? models_try_load_codex_cache(home) : 0
	if x_added == 0 {
		model_catalog_push_unique("gpt-6.2-sol", "GPT-6.2-Sol", "GPT-6.2-Sol", .Codex, 1)
		model_catalog_push_unique("gpt-6.2-astra", "GPT-6.2-Astra", "GPT-6.2-Astra", .Codex, 1)
		model_catalog_push_unique("gpt-6.1-terra", "GPT-6.1 Terra", "GPT-6.1 Terra", .Codex, 1)
		model_catalog_push_unique("gpt-6-astra", "GPT-6-Astra", "GPT-6-Astra", .Codex, 1)
	}

	// 3. Gemini 4 models (live Antigravity `agy` CLI models: Neon, Carbon, Hydrogen!)
	model_catalog_push_unique("gemini-4-neon-high", "Gemini 4 Neon", "4 Neon", .Gemini, 3)
	model_catalog_push_unique("gemini-4-carbon-high", "Gemini 4 Carbon", "4 Carbon", .Gemini, 3)
	model_catalog_push_unique("gemini-4-hydrogen-high", "Gemini 4 Hydrogen", "4 Hydrogen", .Gemini, 3)
	sync.atomic_store(&g_model_catalog_ready, true)
}

model_catalog_slice :: proc() -> []Model_Spec {
	models_ensure_catalog()
	return g_model_catalog[:g_model_catalog_count]
}

model_index_by_id :: proc(id: string) -> int {
	cat := model_catalog_slice()
	for m, idx in cat {
		if m.id == id do return idx
	}
	// Legacy alias mapping for older saved state
	if id == "codex" {
		for m, idx in cat {
			if m.provider == .Codex do return idx
		}
	}
	if strings.has_prefix(id, "gemini-") {
		for m, idx in cat {
			if m.provider == .Gemini do return idx
		}
	}
	return 0
}

model_spec_by_id :: proc(id: string) -> Model_Spec {
	cat := model_catalog_slice()
	if len(cat) == 0 do return Model_Spec{id = DEFAULT_MODEL_ID, label = "Claude Haiku 4.5", short = "Haiku 4.5", provider = .Claude, logo_id = 0}
	return cat[model_index_by_id(id)]
}

provider_name :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Gemini: return "gemini"
	}
	return "claude"
}

Followup_Mode :: enum {
	Queue, // Default (matches T3 Code): Enter queues while running, ⌘Enter steers!
	Steer, // Enter steers immediately while running, ⌘Enter queues!
}

Store_Prefs :: struct {
	onboarding_completed:  bool,
	dark_mode:             bool,
	theme_preset:          int,
	tint_surfaces:         bool,
	full_width:            bool,
	ui_zoom:               f32,
	sidebar_side:          int,
	sidebar_width:         f32,
	size_tier:             int,
	locale:                int,
	alerts_on:             bool,
	sounds_on:             bool,
	followup_mode:         int, // 0 = Queue (T3 Code default), 1 = Steer
	default_model:         string,
	last_active_thread_id: string,
}

Store_Group :: struct {
	name: string,
	path: string,
}

Store_Message :: struct {
	from_user:          bool,
	model_id:           string,
	text:               string,
	steps:              [dynamic]string,
	attachments:        [dynamic]string,
	started_at:         i64,
	worked_secs:        int,
	mention:            Message_Mention_Info,
	// Runtime-only UI state (not serialized to disk; finished chats default collapsed!)
	steps_user_toggled: bool,
	steps_expanded:     bool,
	steps_scroll_y:     f32,
}

Queued_Message :: struct {
	id:          string,
	prompt:      string,
	model_id:    string,
	cwd:         string,
	attachments: [dynamic]string,
	queued_at:   i64,
}

queued_message_destroy :: proc(q: ^Queued_Message) {
	delete(q.id)
	delete(q.prompt)
	delete(q.model_id)
	delete(q.cwd)
	for a in q.attachments do delete(a)
	delete(q.attachments)
	q^ = {}
}

Approval_Status :: enum {
	Pending,
	Approved,
	Dismissed,
	Failed,
}

approval_status_str :: proc(st: Approval_Status) -> string {
	switch st {
	case .Pending:   return "pending"
	case .Approved:  return "approved"
	case .Dismissed: return "dismissed"
	case .Failed:    return "failed"
	}
	return "pending"
}

approval_status_from_str :: proc(s: string) -> Approval_Status {
	switch s {
	case "approved":  return .Approved
	case "dismissed": return .Dismissed
	case "failed":    return .Failed
	}
	return .Pending
}

Pending_Approval :: struct {
	id:               string,
	thread_id:        string,
	source_name:      string,
	action_kind:      string, // "slack_reply", "github_comment", "linear_comment", "webhook_post"
	target_label:     string,
	channel_or_url:   string,
	thread_ts_or_ref: string,
	draft_text:       string,
	status:           Approval_Status,
	error_msg:        string,
	created_ms:       i64,
}

pending_approval_destroy :: proc(a: ^Pending_Approval) {
	delete(a.id)
	delete(a.thread_id)
	delete(a.source_name)
	delete(a.action_kind)
	delete(a.target_label)
	delete(a.channel_or_url)
	delete(a.thread_ts_or_ref)
	delete(a.draft_text)
	delete(a.error_msg)
	a^ = {}
}

pending_approval_clone :: proc(a: ^Pending_Approval, allocator := context.allocator) -> Pending_Approval {
	return Pending_Approval{
		id               = strings.clone(a.id, allocator),
		thread_id        = strings.clone(a.thread_id, allocator),
		source_name      = strings.clone(a.source_name, allocator),
		action_kind      = strings.clone(a.action_kind, allocator),
		target_label     = strings.clone(a.target_label, allocator),
		channel_or_url   = strings.clone(a.channel_or_url, allocator),
		thread_ts_or_ref = strings.clone(a.thread_ts_or_ref, allocator),
		draft_text       = strings.clone(a.draft_text, allocator),
		status           = a.status,
		error_msg        = strings.clone(a.error_msg, allocator),
		created_ms       = a.created_ms,
	}
}

Store_Thread :: struct {
	id:                      string,
	parent_id:               string,
	kind:                    string,
	group_idx:               int,
	title:                   string,
	cwd:                     string,
	model_id:                string,
	last_provider:           string,
	claude_sid:              string,
	codex_sid:               string,
	gemini_sid:              string,
	running:                 bool,
	pinned:                  bool,
	archived:                bool,
	last_error:              string,
	updated_at:              i64,
	parent_synced_msg_count: int,
	// Reactive Event Engine routing & provenance taint state
	event_route_id:          string,
	event_thread_key:        string,
	tainted:                 bool,
	taint_source:            string,
	taint_since_ms:          i64,
	messages:                [dynamic]Store_Message,
	queued:                  [dynamic]Queued_Message,
	// Context window usage reported by the agent CLI (limits.odin); 0 = unknown
	ctx_used_tokens:         i64,
	ctx_window_tokens:       i64,
	ctx_model:               string,
}

Store_State :: struct {
	version:           int,
	prefs:             Store_Prefs,
	groups:            [dynamic]Store_Group,
	threads:           [dynamic]Store_Thread,
	pending_approvals: [dynamic]Pending_Approval,
}

store_prefs_default :: proc() -> Store_Prefs {
	return Store_Prefs{
		onboarding_completed = false,
		dark_mode            = true,
		theme_preset         = 0,
		tint_surfaces        = false,
		full_width           = false,
		ui_zoom              = 1.0,
		sidebar_side         = 0,
		sidebar_width        = 244.0,
		size_tier            = 0,
		locale               = 0,
		alerts_on            = true,
		sounds_on            = true,
		default_model        = strings.clone(DEFAULT_MODEL_ID),
	}
}

store_prefs_destroy :: proc(p: ^Store_Prefs) {
	delete(p.default_model)
	p.default_model = ""
	delete(p.last_active_thread_id)
	p.last_active_thread_id = ""
}

store_message_destroy :: proc(m: ^Store_Message) {
	delete(m.model_id)
	delete(m.text)
	for s in m.steps do delete(s)
	delete(m.steps)
	for a in m.attachments do delete(a)
	delete(m.attachments)
	message_mention_info_destroy(&m.mention)
	m^ = {}
}

store_thread_destroy :: proc(t: ^Store_Thread) {
	delete(t.id)
	delete(t.parent_id)
	delete(t.kind)
	delete(t.title)
	delete(t.cwd)
	delete(t.model_id)
	delete(t.last_provider)
	delete(t.claude_sid)
	delete(t.codex_sid)
	delete(t.gemini_sid)
	delete(t.last_error)
	delete(t.event_route_id)
	delete(t.event_thread_key)
	delete(t.taint_source)
	delete(t.ctx_model)
	for &m in t.messages do store_message_destroy(&m)
	delete(t.messages)
	for &q in t.queued do queued_message_destroy(&q)
	delete(t.queued)
	t^ = {}
}

store_state_init :: proc(s: ^Store_State) {
	s^ = Store_State{
		version = 1,
		prefs   = store_prefs_default(),
	}
}

store_state_destroy :: proc(s: ^Store_State) {
	store_prefs_destroy(&s.prefs)
	for &g in s.groups {
		delete(g.name)
		delete(g.path)
	}
	delete(s.groups)
	for &t in s.threads {
		store_thread_destroy(&t)
	}
	delete(s.threads)
	for &pa in s.pending_approvals {
		pending_approval_destroy(&pa)
	}
	delete(s.pending_approvals)
	s^ = {}
}

store_find_pending_approval :: proc(s: ^Store_State, approval_id: string) -> int {
	for &pa, idx in s.pending_approvals {
		if pa.id == approval_id do return idx
	}
	return -1
}

store_thread_has_pending_approval :: proc(s: ^Store_State, thread_id: string) -> bool {
	if len(thread_id) == 0 do return false
	for &pa in s.pending_approvals {
		if pa.thread_id == thread_id && pa.status == .Pending do return true
	}
	return false
}

store_find_thread :: proc(s: ^Store_State, thread_id: string) -> int {
	for &t, idx in s.threads {
		if t.id == thread_id do return idx
	}
	return -1
}

// ── Isolated Storage Paths (~/.diri-odin/) ───────────────────────────────────

diri_data_dir :: proc(allocator := context.allocator) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return strings.clone("/tmp/.diri-odin", allocator)
	return fmt.aprintf("%s/.diri-odin", home, allocator = allocator)
}

diri_ensure_data_dir :: proc() -> string {
	dir := diri_data_dir(context.temp_allocator)
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	diri_posix_mkdir_0700(cdir)
	return dir
}

diri_default_sock_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/daemon.sock", diri_ensure_data_dir(), allocator = allocator)
}

diri_default_state_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/state.json", diri_ensure_data_dir(), allocator = allocator)
}

diri_default_log_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/daemon.log", diri_ensure_data_dir(), allocator = allocator)
}

// ── Clean JSON Encoder Helpers ───────────────────────────────────────────────

json_write_str :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '"':  strings.write_string(sb, "\\\"")
		case '\\': strings.write_string(sb, "\\\\")
		case '\n': strings.write_string(sb, "\\n")
		case '\r': strings.write_string(sb, "\\r")
		case '\t': strings.write_string(sb, "\\t")
		case '\b': strings.write_string(sb, "\\b")
		case '\f': strings.write_string(sb, "\\f")
		case:
			if b < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", int(b))
			} else {
				strings.write_byte(sb, b)
			}
		}
	}
	strings.write_byte(sb, '"')
}

json_write_prefs :: proc(sb: ^strings.Builder, p: ^Store_Prefs) {
	strings.write_string(sb, "{\"onboarding_completed\":")
	strings.write_string(sb, p.onboarding_completed ? "true" : "false")
	strings.write_string(sb, ",\"dark_mode\":")
	strings.write_string(sb, p.dark_mode ? "true" : "false")
	fmt.sbprintf(sb, ",\"theme_preset\":%d", p.theme_preset)
	strings.write_string(sb, ",\"tint_surfaces\":")
	strings.write_string(sb, p.tint_surfaces ? "true" : "false")
	strings.write_string(sb, ",\"full_width\":")
	strings.write_string(sb, p.full_width ? "true" : "false")
	uz := (p.ui_zoom >= 0.70 && p.ui_zoom <= 1.60) ? p.ui_zoom : f32(1.0)
	fmt.sbprintf(sb, ",\"ui_zoom\":%.2f", uz)
	fmt.sbprintf(sb, ",\"sidebar_side\":%d", p.sidebar_side)
	fmt.sbprintf(sb, ",\"sidebar_width\":%.1f", p.sidebar_width)
	fmt.sbprintf(sb, ",\"size_tier\":%d", p.size_tier)
	fmt.sbprintf(sb, ",\"locale\":%d", p.locale)
	strings.write_string(sb, ",\"alerts_on\":")
	strings.write_string(sb, p.alerts_on ? "true" : "false")
	strings.write_string(sb, ",\"sounds_on\":")
	strings.write_string(sb, p.sounds_on ? "true" : "false")
	fmt.sbprintf(sb, ",\"followup_mode\":%d", clamp(p.followup_mode, 0, 1))
	strings.write_string(sb, ",\"default_model\":")
	json_write_str(sb, len(p.default_model) > 0 ? p.default_model : DEFAULT_MODEL_ID)
	if len(p.last_active_thread_id) > 0 {
		strings.write_string(sb, ",\"last_active_thread_id\":")
		json_write_str(sb, p.last_active_thread_id)
	}
	strings.write_byte(sb, '}')
}

store_state_write_json :: proc(sb: ^strings.Builder, s: ^Store_State, include_running: bool = true) {
	strings.write_string(sb, "{\"version\":")
	fmt.sbprintf(sb, "%d,\"prefs\":", max(1, s.version))
	json_write_prefs(sb, &s.prefs)

	strings.write_string(sb, ",\"groups\":[")
	for &g, gi in s.groups {
		if gi > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"name\":")
		json_write_str(sb, g.name)
		strings.write_string(sb, ",\"path\":")
		json_write_str(sb, g.path)
		strings.write_byte(sb, '}')
	}

	strings.write_string(sb, "],\"threads\":[")
	for &t, ti in s.threads {
		if ti > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"id\":")
		json_write_str(sb, t.id)
		if len(t.parent_id) > 0 {
			strings.write_string(sb, ",\"parent_id\":")
			json_write_str(sb, t.parent_id)
		}
		if len(t.kind) > 0 {
			strings.write_string(sb, ",\"kind\":")
			json_write_str(sb, t.kind)
		}
		fmt.sbprintf(sb, ",\"group_idx\":%d", t.group_idx)
		strings.write_string(sb, ",\"title\":")
		json_write_str(sb, t.title)
		strings.write_string(sb, ",\"cwd\":")
		json_write_str(sb, t.cwd)
		strings.write_string(sb, ",\"model_id\":")
		json_write_str(sb, len(t.model_id) > 0 ? t.model_id : DEFAULT_MODEL_ID)
		strings.write_string(sb, ",\"last_provider\":")
		json_write_str(sb, t.last_provider)
		strings.write_string(sb, ",\"claude_sid\":")
		json_write_str(sb, t.claude_sid)
		strings.write_string(sb, ",\"codex_sid\":")
		json_write_str(sb, t.codex_sid)
		strings.write_string(sb, ",\"gemini_sid\":")
		json_write_str(sb, t.gemini_sid)
		strings.write_string(sb, ",\"running\":")
		strings.write_string(sb, (include_running && t.running) ? "true" : "false")
		strings.write_string(sb, ",\"pinned\":")
		strings.write_string(sb, t.pinned ? "true" : "false")
		strings.write_string(sb, ",\"archived\":")
		strings.write_string(sb, t.archived ? "true" : "false")
		strings.write_string(sb, ",\"last_error\":")
		json_write_str(sb, t.last_error)
		fmt.sbprintf(sb, ",\"updated_at\":%d", t.updated_at)
		if t.parent_synced_msg_count > 0 {
			fmt.sbprintf(sb, ",\"parent_synced_msg_count\":%d", t.parent_synced_msg_count)
		}
		if len(t.event_route_id) > 0 {
			strings.write_string(sb, ",\"event_route_id\":")
			json_write_str(sb, t.event_route_id)
		}
		if len(t.event_thread_key) > 0 {
			strings.write_string(sb, ",\"event_thread_key\":")
			json_write_str(sb, t.event_thread_key)
		}
		if t.tainted {
			strings.write_string(sb, ",\"tainted\":true")
		}
		if len(t.taint_source) > 0 {
			strings.write_string(sb, ",\"taint_source\":")
			json_write_str(sb, t.taint_source)
		}
		if t.taint_since_ms > 0 {
			fmt.sbprintf(sb, ",\"taint_since_ms\":%d", t.taint_since_ms)
		}
		if t.ctx_used_tokens > 0 {
			fmt.sbprintf(sb, ",\"ctx_used\":%d,\"ctx_window\":%d", t.ctx_used_tokens, t.ctx_window_tokens)
			strings.write_string(sb, ",\"ctx_model\":")
			json_write_str(sb, t.ctx_model)
		}
		strings.write_string(sb, ",\"messages\":[")
		for &m, mi in t.messages {
			if mi > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, "{\"from_user\":")
			strings.write_string(sb, m.from_user ? "true" : "false")
			strings.write_string(sb, ",\"model_id\":")
			json_write_str(sb, m.model_id)
			strings.write_string(sb, ",\"text\":")
			json_write_str(sb, m.text)
			strings.write_string(sb, ",\"steps\":[")
			for st, si in m.steps {
				if si > 0 do strings.write_byte(sb, ',')
				json_write_str(sb, st)
			}
			strings.write_byte(sb, ']')
			if len(m.attachments) > 0 {
				strings.write_string(sb, ",\"attachments\":[")
				for att, ai in m.attachments {
					if ai > 0 do strings.write_byte(sb, ',')
					json_write_str(sb, att)
				}
				strings.write_byte(sb, ']')
			}
			if m.started_at > 0 {
				fmt.sbprintf(sb, ",\"started_at\":%d", m.started_at)
			}
			if m.worked_secs > 0 {
				fmt.sbprintf(sb, ",\"worked_secs\":%d", m.worked_secs)
			}
			if m.mention.is_cross_agent || len(m.mention.child_thread_id) > 0 || len(m.mention.reply_to_sender) > 0 {
				strings.write_string(sb, ",\"mention\":")
				message_mention_info_write_json(sb, &m.mention)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, ']')
		if len(t.queued) > 0 {
			strings.write_string(sb, ",\"queued\":[")
			for &q, qi in t.queued {
				if qi > 0 do strings.write_byte(sb, ',')
				strings.write_string(sb, "{\"id\":")
				json_write_str(sb, q.id)
				strings.write_string(sb, ",\"prompt\":")
				json_write_str(sb, q.prompt)
				strings.write_string(sb, ",\"model_id\":")
				json_write_str(sb, q.model_id)
				if len(q.cwd) > 0 {
					strings.write_string(sb, ",\"cwd\":")
					json_write_str(sb, q.cwd)
				}
				if len(q.attachments) > 0 {
					strings.write_string(sb, ",\"attachments\":[")
					for att, ai in q.attachments {
						if ai > 0 do strings.write_byte(sb, ',')
						json_write_str(sb, att)
					}
					strings.write_byte(sb, ']')
				}
				if q.queued_at > 0 {
					fmt.sbprintf(sb, ",\"queued_at\":%d", q.queued_at)
				}
				strings.write_byte(sb, '}')
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]")
	if len(s.pending_approvals) > 0 {
		strings.write_string(sb, ",\"pending_approvals\":[")
		for &pa, pi in s.pending_approvals {
			if pi > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, "{\"id\":")
			json_write_str(sb, pa.id)
			strings.write_string(sb, ",\"thread_id\":")
			json_write_str(sb, pa.thread_id)
			strings.write_string(sb, ",\"source_name\":")
			json_write_str(sb, pa.source_name)
			strings.write_string(sb, ",\"action_kind\":")
			json_write_str(sb, pa.action_kind)
			strings.write_string(sb, ",\"target_label\":")
			json_write_str(sb, pa.target_label)
			strings.write_string(sb, ",\"channel_or_url\":")
			json_write_str(sb, pa.channel_or_url)
			strings.write_string(sb, ",\"thread_ts_or_ref\":")
			json_write_str(sb, pa.thread_ts_or_ref)
			strings.write_string(sb, ",\"draft_text\":")
			json_write_str(sb, pa.draft_text)
			strings.write_string(sb, ",\"status\":")
			json_write_str(sb, approval_status_str(pa.status))
			if len(pa.error_msg) > 0 {
				strings.write_string(sb, ",\"error_msg\":")
				json_write_str(sb, pa.error_msg)
			}
			fmt.sbprintf(sb, ",\"created_ms\":%d}", pa.created_ms)
		}
		strings.write_byte(sb, ']')
	}
	strings.write_byte(sb, '}')
}

// ── Clean JSON Decoder Helpers ───────────────────────────────────────────────

json_obj_str :: proc(obj: json.Object, key: string, fallback: string = "") -> string {
	v, ok := obj[key]
	if !ok do return fallback
	if s, is_s := v.(json.String); is_s do return s
	return fallback
}

json_obj_bool :: proc(obj: json.Object, key: string, fallback: bool = false) -> bool {
	v, ok := obj[key]
	if !ok do return fallback
	if b, is_b := v.(json.Boolean); is_b do return b
	return fallback
}

json_obj_int :: proc(obj: json.Object, key: string, fallback: int = 0) -> int {
	v, ok := obj[key]
	if !ok do return fallback
	if n, is_i := v.(json.Integer); is_i do return int(n)
	if f, is_f := v.(json.Float); is_f do return int(f)
	return fallback
}

json_obj_i64 :: proc(obj: json.Object, key: string, fallback: i64 = 0) -> i64 {
	v, ok := obj[key]
	if !ok do return fallback
	if n, is_i := v.(json.Integer); is_i do return i64(n)
	if f, is_f := v.(json.Float); is_f do return i64(f)
	return fallback
}

json_obj_f32 :: proc(obj: json.Object, key: string, fallback: f32 = 0) -> f32 {
	v, ok := obj[key]
	if !ok do return fallback
	if f, is_f := v.(json.Float); is_f do return f32(f)
	if n, is_i := v.(json.Integer); is_i do return f32(n)
	return fallback
}

store_prefs_from_json :: proc(obj: json.Object, p: ^Store_Prefs) {
	p.onboarding_completed = json_obj_bool(obj, "onboarding_completed", p.onboarding_completed)
	p.dark_mode = json_obj_bool(obj, "dark_mode", p.dark_mode)
	p.theme_preset = clamp(json_obj_int(obj, "theme_preset", p.theme_preset), 0, 5)
	p.tint_surfaces = json_obj_bool(obj, "tint_surfaces", p.tint_surfaces)
	p.full_width = json_obj_bool(obj, "full_width", p.full_width)
	uz := json_obj_f32(obj, "ui_zoom", p.ui_zoom > 0 ? p.ui_zoom : 1.0)
	p.ui_zoom = clamp(uz, 0.70, 1.60)
	p.sidebar_side = clamp(json_obj_int(obj, "sidebar_side", p.sidebar_side), 0, 1)
	p.sidebar_width = clamp(json_obj_f32(obj, "sidebar_width", p.sidebar_width), 192.0, 360.0)
	p.size_tier = clamp(json_obj_int(obj, "size_tier", p.size_tier), 0, 1)
	p.locale = clamp(json_obj_int(obj, "locale", p.locale), 0, 2)
	p.alerts_on = json_obj_bool(obj, "alerts_on", p.alerts_on)
	p.sounds_on = json_obj_bool(obj, "sounds_on", p.sounds_on)
	p.followup_mode = clamp(json_obj_int(obj, "followup_mode", p.followup_mode), 0, 1)
	dm := json_obj_str(obj, "default_model", "")
	if len(dm) > 0 {
		delete(p.default_model)
		p.default_model = strings.clone(dm)
	}
	if _, has_lat := obj["last_active_thread_id"]; has_lat {
		lat := json_obj_str(obj, "last_active_thread_id", "")
		delete(p.last_active_thread_id)
		p.last_active_thread_id = strings.clone(lat)
	}
}

store_state_parse_obj :: proc(root: json.Object, out: ^Store_State) -> bool {
	store_state_destroy(out)
	store_state_init(out)
	out.version = json_obj_int(root, "version", 1)

	if pv, ok := root["prefs"]; ok {
		if pobj, is_o := pv.(json.Object); is_o {
			store_prefs_from_json(pobj, &out.prefs)
		}
	}

	if gv, ok := root["groups"]; ok {
		if garr, is_a := gv.(json.Array); is_a {
			for item in garr {
				if gobj, is_o := item.(json.Object); is_o {
					append(&out.groups, Store_Group{
						name = strings.clone(json_obj_str(gobj, "name", "")),
						path = strings.clone(json_obj_str(gobj, "path", "")),
					})
				}
			}
		}
	}

	if tv, ok := root["threads"]; ok {
		if tarr, is_a := tv.(json.Array); is_a {
			for item in tarr {
				if tobj, is_o := item.(json.Object); is_o {
					th := Store_Thread{
						id            = strings.clone(json_obj_str(tobj, "id", "")),
						parent_id     = strings.clone(json_obj_str(tobj, "parent_id", "")),
						kind          = strings.clone(json_obj_str(tobj, "kind", "")),
						group_idx     = json_obj_int(tobj, "group_idx", 0),
						title         = strings.clone(json_obj_str(tobj, "title", "")),
						cwd           = strings.clone(json_obj_str(tobj, "cwd", "")),
						model_id      = strings.clone(json_obj_str(tobj, "model_id", DEFAULT_MODEL_ID)),
						last_provider = strings.clone(json_obj_str(tobj, "last_provider", "")),
						claude_sid    = strings.clone(json_obj_str(tobj, "claude_sid", "")),
						codex_sid     = strings.clone(json_obj_str(tobj, "codex_sid", "")),
						gemini_sid    = strings.clone(json_obj_str(tobj, "gemini_sid", "")),
						running       = json_obj_bool(tobj, "running", false),
						pinned        = json_obj_bool(tobj, "pinned", false),
						archived      = json_obj_bool(tobj, "archived", false),
						last_error              = strings.clone(json_obj_str(tobj, "last_error", "")),
						updated_at              = json_obj_i64(tobj, "updated_at", 0),
						parent_synced_msg_count = json_obj_int(tobj, "parent_synced_msg_count", 0),
						event_route_id          = strings.clone(json_obj_str(tobj, "event_route_id", "")),
						event_thread_key        = strings.clone(json_obj_str(tobj, "event_thread_key", "")),
						tainted                 = json_obj_bool(tobj, "tainted", false),
						taint_source            = strings.clone(json_obj_str(tobj, "taint_source", "")),
						taint_since_ms          = json_obj_i64(tobj, "taint_since_ms", 0),
						ctx_used_tokens         = json_obj_i64(tobj, "ctx_used", 0),
						ctx_window_tokens       = json_obj_i64(tobj, "ctx_window", 0),
						ctx_model               = strings.clone(json_obj_str(tobj, "ctx_model", "")),
					}
					if mv, mok := tobj["messages"]; mok {
						if marr, is_ma := mv.(json.Array); is_ma {
							for mitem in marr {
								if mobj, is_mo := mitem.(json.Object); is_mo {
									msg := Store_Message{
										from_user   = json_obj_bool(mobj, "from_user", false),
										model_id    = strings.clone(json_obj_str(mobj, "model_id", "")),
										text        = strings.clone(json_obj_str(mobj, "text", "")),
										started_at  = json_obj_i64(mobj, "started_at", 0),
										worked_secs = json_obj_int(mobj, "worked_secs", 0),
									}
									if sv, sok := mobj["steps"]; sok {
										if sarr, is_sa := sv.(json.Array); is_sa {
											for sitem in sarr {
												if ss, is_ss := sitem.(json.String); is_ss {
													append(&msg.steps, strings.clone(ss))
												}
											}
										}
									}
									if av, aok := mobj["attachments"]; aok {
										if aarr, is_aa := av.(json.Array); is_aa {
											for aitem in aarr {
												if sa, is_sa := aitem.(json.String); is_sa && len(sa) > 0 {
													append(&msg.attachments, strings.clone(sa))
												}
											}
										}
									}
									if mnv, mnok := mobj["mention"]; mnok {
										if mnobj, is_mno := mnv.(json.Object); is_mno {
											msg.mention = message_mention_info_from_json(mnobj)
										}
									}
									append(&th.messages, msg)
								}
							}
						}
					}
					if qv, qok := tobj["queued"]; qok {
						if qarr, is_qa := qv.(json.Array); is_qa {
							for qitem in qarr {
								if qobj, is_qo := qitem.(json.Object); is_qo {
									qm := Queued_Message{
										id        = strings.clone(json_obj_str(qobj, "id", "")),
										prompt    = strings.clone(json_obj_str(qobj, "prompt", "")),
										model_id  = strings.clone(json_obj_str(qobj, "model_id", "")),
										cwd       = strings.clone(json_obj_str(qobj, "cwd", "")),
										queued_at = json_obj_i64(qobj, "queued_at", 0),
									}
									if av, aok := qobj["attachments"]; aok {
										if aarr, is_aa := av.(json.Array); is_aa {
											for aitem in aarr {
												if sa, is_sa := aitem.(json.String); is_sa && len(sa) > 0 {
													append(&qm.attachments, strings.clone(sa))
												}
											}
										}
									}
									if len(qm.prompt) > 0 || len(qm.attachments) > 0 {
										append(&th.queued, qm)
									} else {
										queued_message_destroy(&qm)
									}
								}
							}
						}
					}
					append(&out.threads, th)
				}
			}
		}
	}

	if pav, ok := root["pending_approvals"]; ok {
		if paarr, is_a := pav.(json.Array); is_a {
			for item in paarr {
				if pao, is_o := item.(json.Object); is_o {
					append(&out.pending_approvals, Pending_Approval{
						id               = strings.clone(json_obj_str(pao, "id", "")),
						thread_id        = strings.clone(json_obj_str(pao, "thread_id", "")),
						source_name      = strings.clone(json_obj_str(pao, "source_name", "")),
						action_kind      = strings.clone(json_obj_str(pao, "action_kind", "")),
						target_label     = strings.clone(json_obj_str(pao, "target_label", "")),
						channel_or_url   = strings.clone(json_obj_str(pao, "channel_or_url", "")),
						thread_ts_or_ref = strings.clone(json_obj_str(pao, "thread_ts_or_ref", "")),
						draft_text       = strings.clone(json_obj_str(pao, "draft_text", "")),
						status           = approval_status_from_str(json_obj_str(pao, "status", "pending")),
						error_msg        = strings.clone(json_obj_str(pao, "error_msg", "")),
						created_ms       = json_obj_i64(pao, "created_ms", 0),
					})
				}
			}
		}
	}
	return true
}

store_state_parse_json :: proc(data: []u8, out: ^Store_State) -> bool {
	val, err := json.parse(data)
	if err != .None do return false
	defer json.destroy_value(val)
	root, is_obj := val.(json.Object)
	if !is_obj do return false
	return store_state_parse_obj(root, out)
}

store_state_save_atomic :: proc(path: string, s: ^Store_State) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	// On disk, never persist `running = true` so after a Mac reboot threads load cleanly ready to resume!
	store_state_write_json(&sb, s, false)
	bytes := transmute([]u8)strings.to_string(sb)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return diri_atomic_write_file(cpath, raw_data(bytes), i32(len(bytes))) == 0
}

store_state_load :: proc(path: string, out: ^Store_State) -> bool {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	return store_state_parse_json(data, out)
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_state_store_roundtrip_and_atomic_save :: proc(t: ^testing.T) {
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)

	s.prefs.onboarding_completed = true
	s.prefs.theme_preset = 1 // Rosé Pine
	s.prefs.tint_surfaces = true
	s.prefs.sidebar_width = 272.0
	delete(s.prefs.default_model)
	s.prefs.default_model = strings.clone("gemini-2.5-flash")

	append(&s.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})

	th := Store_Thread{
		id            = strings.clone("t-100"),
		group_idx     = 0,
		title         = strings.clone("Refactor \"quote\"\nnewline"),
		model_id      = strings.clone("claude-haiku-4-5"),
		last_provider = strings.clone("claude"),
		claude_sid    = strings.clone("sid-claude-abc"),
		gemini_sid    = strings.clone("sid-gem-xyz"),
		running       = true,
		updated_at    = 1796218000,
	}
	msg := Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-haiku-4-5"),
		text      = strings.clone("Line 1\n```odin\nfmt.println(\"hi\")\n```"),
	}
	append(&msg.steps, strings.clone("Read src/main.odin"))
	append(&th.messages, msg)
	append(&s.threads, th)

	tmp_path := "/tmp/diri_odin_test_state.json"
	defer {
		cpath := strings.clone_to_cstring(tmp_path, context.temp_allocator)
		diri_unlink_file(cpath)
	}

	ok := store_state_save_atomic(tmp_path, &s)
	testing.expect(t, ok, "atomic save must succeed")

	loaded: Store_State
	defer store_state_destroy(&loaded)
	ok2 := store_state_load(tmp_path, &loaded)
	testing.expect(t, ok2, "load must succeed")
	if !ok2 do return
	testing.expect_value(t, loaded.prefs.onboarding_completed, true)
	testing.expect_value(t, loaded.prefs.theme_preset, 1)
	testing.expect_value(t, loaded.prefs.default_model, "gemini-2.5-flash")
	testing.expect_value(t, len(loaded.groups), 1)
	testing.expect_value(t, loaded.groups[0].name, "diri")
	testing.expect_value(t, len(loaded.threads), 1)
	testing.expect_value(t, loaded.threads[0].claude_sid, "sid-claude-abc")
	testing.expect_value(t, loaded.threads[0].gemini_sid, "sid-gem-xyz")
	testing.expect_value(t, loaded.threads[0].running, false) // reboot safety!
	testing.expect_value(t, len(loaded.threads[0].messages), 1)
	testing.expect_value(t, len(loaded.threads[0].messages[0].steps), 1)
	testing.expect_value(t, loaded.threads[0].messages[0].steps[0], "Read src/main.odin")
}

package diri

import "core:encoding/json"
import "core:strings"

// ── Codex speed and Persistent ──────────────────────────────────────────────
// Both stand beside a Codex model's name in the composer's picker (model_line.odin), as Code Mode
// does for Claude.
//
// Speed. Codex lists, per model, the service tiers it can run at besides its standard one:
// `model/list` serviceTiers[] / models_cache.json service_tiers[], each {id, name, description}
// ("priority" is named "Fast", "ultrafast" "Ultrafast", on codex-cli 0.172). Nothing here names a
// tier: the ids, names and descriptions are the CLI's. Each chat has its own choice
// (Store_Thread.speed), one for all its models, and a model without that tier runs at its standard
// speed. effort.json ("speed":{"codex":"priority"}) is what a new chat starts with: the home
// composer's last pick. It goes as `serviceTier` on thread/start, thread/resume and turn/start (codex_server.odin),
// and as `-c service_tier=` to `codex exec` (remote chats, agent_runner.odin). turn/start's
// serviceTier stays with the thread, so the turns Codex starts for a goal run at it too.
//
// Persistent. Codex keeps a goal per thread (thread/goal/set, thread/goal/clear; feature `goals`):
// while one is active it starts the next turn by itself when a turn ends, until it marks the goal
// complete. Each chat has its own setting (Store_Thread.codex_persistent); with it on, each message
// becomes the thread's goal and the app-server stays open between those turns. Turned off, the
// chat's goal is cleared before its next turn; Stop pauses it. Verified on codex-cli 0.172:
//   - thread/goal/set {threadId, objective, status:"active", origin:"user"} on an idle thread starts a
//     turn of its own; sent right after turn/start, the goal joins that turn.
//   - thread/goal/updated {threadId, turnId?, goal{status,...}} comes after each step; status is one
//     of active, paused, blocked, usageLimited, budgetLimited, complete.
//   - With the goal still active, turn/completed is followed at once by turn/started.
//   - Ephemeral threads refuse goals (Diri's threads are not ephemeral).

Model_Tier :: struct {
	id, name, desc: string,
}

// The tiers in `m[key]` (an array of {id, name, description}), allocated with `allocator`.
codex_tiers_parse :: proc(m: json.Object, key: string, allocator := context.allocator) -> []Model_Tier {
	arr, ok := m[key].(json.Array)
	if !ok || len(arr) == 0 do return nil
	out := make([dynamic]Model_Tier, 0, len(arr), allocator)
	for v in arr {
		o, is_o := v.(json.Object)
		if !is_o do continue
		id := json_obj_str(o, "id", "")
		if len(id) == 0 || len(id) > CODEX_TIER_ID_MAX do continue
		name := json_obj_str(o, "name", id)
		append(&out, Model_Tier{id = strings.clone(id, allocator), name = strings.clone(name, allocator), desc = strings.clone(json_obj_str(o, "description", ""), allocator)})
	}
	return out[:]
}

// model-cache.json: `,"tiers":[{"id","name","description"}]`, read back by codex_tiers_parse.
codex_tiers_write :: proc(sb: ^strings.Builder, tiers: []Model_Tier) {
	strings.write_string(sb, `,"tiers":[`)
	for t, i in tiers {
		strings.write_string(sb, i == 0 ? `{"id":` : `,{"id":`)
		json_write_str(sb, t.id)
		strings.write_string(sb, `,"name":`)
		json_write_str(sb, t.name)
		strings.write_string(sb, `,"description":`)
		json_write_str(sb, t.desc)
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

CODEX_TIER_ID_MAX :: 32

// ── Speed ───────────────────────────────────────────────────────────────────

// Standard speed, as turn/start's serviceTier takes it ("Use \"default\" for standard speed"). Chosen in
// the picker once Fast was on; until then nothing is sent and Codex's own config decides.
SPEED_STANDARD :: "default"

// A chat started before any speed was picked. Written down, so a later pick on the home page
// doesn't reach it.
SPEED_UNSET :: "unset"

// The chat's speed: a tier id, SPEED_STANDARD or SPEED_UNSET. No chat, or one that hasn't run Codex
// yet = what a new one starts with.
chat_speed :: proc(th: ^Store_Thread) -> string {
	if th != nil && len(th.speed) > 0 do return th.speed
	id := speed_selected(.Codex)
	return len(id) > 0 ? id : SPEED_UNSET
}

chat_speed_set :: proc(speed: ^string, id: string) {
	if len(id) == 0 || len(id) > CODEX_TIER_ID_MAX || speed^ == id do return
	delete(speed^)
	speed^ = strings.clone(id)
}

// The tier `spec` runs at in `th`, when the model offers it. ok = false: standard.
speed_for_spec :: proc(spec: Model_Spec, th: ^Store_Thread) -> (t: Model_Tier, ok: bool) {
	if len(spec.tiers) == 0 do return
	id := len(spec.speed) > 0 ? spec.speed : chat_speed(th)
	for tier in spec.tiers do if tier.id == id do return tier, true
	return
}

// The serviceTier sent with a turn of `model_id` in `th`: a tier id, SPEED_STANDARD, or "" = never
// chosen (nothing is sent). A choice the model doesn't offer runs it at standard.
speed_wire_for_model :: proc(model_id: string, th: ^Store_Thread) -> string {
	if len(model_id) == 0 || model_is_cli_default(model_id) do return ""
	spec := model_spec_by_id(model_id)
	if spec.provider != .Codex || chat_speed(th) == SPEED_UNSET do return ""
	t, ok := speed_for_spec(spec, th)
	return ok ? t.id : SPEED_STANDARD
}

// What a click on the speed picks: from standard, each tier the model offers, then standard again.
speed_next :: proc(spec: Model_Spec, th: ^Store_Thread) -> string {
	cur, on := speed_for_spec(spec, th)
	if !on do return len(spec.tiers) > 0 ? spec.tiers[0].id : SPEED_STANDARD
	for t, i in spec.tiers do if t.id == cur.id && i + 1 < len(spec.tiers) do return spec.tiers[i + 1].id
	return SPEED_STANDARD
}

// The picker's click: the open chat's speed, or on the home page the next new chat's.
speed_cycle :: proc(app: ^App_State, spec: Model_Spec) {
	if len(spec.tiers) == 0 do return
	live := app_active_store_thread(app)
	id := speed_next(spec, live)
	if live == nil {
		speed_select(.Codex, id)
		return
	}
	p := send_instant_find(&app.client, live.id)
	if p != nil do chat_speed_set(&p.speed, id) // goes with its first prompt
	if (p == nil || p.phase == .Sent || p.phase == .Resolved) && daemon_client_connected(&app.client) {
		_ = daemon_client_set_thread_speed(&app.client, p != nil && len(p.real_id) > 0 ? p.real_id : live.id, id)
	}
	chat_speed_set(&live.speed, id) // optimistic; the state broadcast confirms
}

daemon_client_set_thread_speed :: proc(c: ^Daemon_Client, thread_id, id: string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_thread_speed","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"speed":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// {"op":"set_thread_speed","thread_id","speed"}: from the next turn on.
chat_speed_daemon_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	ti := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	id := json_obj_str(obj, "speed", "")
	if ti < 0 || len(id) == 0 || len(id) > CODEX_TIER_ID_MAX || d.state.threads[ti].speed == id do return
	chat_speed_set(&d.state.threads[ti].speed, id)
	daemon_save_soon(d)
	daemon_state_soon(d)
}

// Gives a Codex chat a speed if it has none, like its effort (chat_effort_pin).
chat_speed_pin :: proc(th: ^Store_Thread, spec: Model_Spec) -> bool {
	if spec.provider != .Codex || len(th.speed) > 0 do return false
	effort_reload() // the app may have written it since
	chat_speed_set(&th.speed, chat_speed(nil))
	return true
}

// The words the picker reserves room for: the longest tier name.
speed_longest_name :: proc(spec: Model_Spec) -> string {
	best := ""
	for t in spec.tiers do if len(t.name) > len(best) do best = t.name
	return best
}

// ── Persistent (thread/goal/*) ──────────────────────────────────────────────

// Codex's goal status, as thread/goal/updated reports it. None = the thread has no goal.
Codex_Goal :: enum u8 {
	None,
	Active,
	Paused,
	Blocked,
	Usage_Limited,
	Budget_Limited,
	Complete,
}

codex_goal_parse :: proc(s: string) -> Codex_Goal {
	switch s {
	case "active":        return .Active
	case "paused":        return .Paused
	case "blocked":       return .Blocked
	case "usageLimited":  return .Usage_Limited
	case "budgetLimited": return .Budget_Limited
	case "complete":      return .Complete
	}
	return .None
}

codex_goal_wire :: proc(g: Codex_Goal) -> string {
	switch g {
	case .None:           return ""
	case .Active:         return "active"
	case .Paused:         return "paused"
	case .Blocked:        return "blocked"
	case .Usage_Limited:  return "usageLimited"
	case .Budget_Limited: return "budgetLimited"
	case .Complete:       return "complete"
	}
	return ""
}

// A goal Codex could take up again: cleared before a turn of a chat with Persistent off.
codex_goal_open :: proc(g: Codex_Goal) -> bool {
	return g != .None && g != .Complete
}

// The home composer's pick for the next new chat.
g_codex_persistent_draft: bool

// ── State ───────────────────────────────────────────────────────────────────

codex_modes_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.speed = strings.clone(json_obj_str(tobj, "speed", ""))
	th.codex_persistent = json_obj_bool(tobj, "codex_persistent", false)
	th.codex_goal = codex_goal_parse(json_obj_str(tobj, "codex_goal", ""))
}

codex_modes_write_thread_json :: proc(sb: ^strings.Builder, th: ^Store_Thread) {
	if len(th.speed) > 0 {
		strings.write_string(sb, `,"speed":`)
		json_write_str(sb, th.speed)
	}
	if th.codex_persistent do strings.write_string(sb, `,"codex_persistent":true`)
	if th.codex_goal != .None {
		strings.write_string(sb, `,"codex_goal":`)
		json_write_str(sb, codex_goal_wire(th.codex_goal))
	}
}

// New thread from a send: the setting the composer showed.
codex_modes_daemon_new_thread :: proc(th: ^Store_Thread, obj: json.Object) {
	th.codex_persistent = json_obj_bool(obj, "codex_persistent", false)
	chat_speed_set(&th.speed, json_obj_str(obj, "speed", ""))
}

// {"op":"set_codex_persistent","thread_id","on"}: from the next turn on; a turn running now keeps
// its goal until it ends, and Stop pauses it.
codex_modes_daemon_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	on := json_obj_bool(obj, "on", false)
	if th.codex_persistent == on do return
	th.codex_persistent = on
	if ji := daemon_find_job(d, th.id); ji >= 0 do codex_server_set_persistent(&d.jobs[ji], on)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

daemon_client_set_codex_persistent :: proc(c: ^Daemon_Client, thread_id: string, on: bool) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_codex_persistent","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, on ? `,"on":true}` : `,"on":false}`)
	return daemon_client_write_line(c, strings.to_string(sb))
}

// daemon_client_send_prompt: a new chat carries the composer's pick, like code_mode_write_send.
codex_modes_write_send :: proc(sb: ^strings.Builder, c: ^Daemon_Client, thread_id, model_id: string) {
	on, speed := g_codex_persistent_draft, chat_speed(nil)
	if p := send_instant_find(c, thread_id); p != nil {
		on, speed = p.codex_persistent, p.speed
	} else if len(thread_id) > 0 && store_find_thread(&c.state, thread_id) >= 0 {
		return
	}
	if on do strings.write_string(sb, `,"codex_persistent":true`)
	if model_spec_by_id(model_id).provider == .Codex && len(speed) > 0 {
		strings.write_string(sb, `,"speed":`)
		json_write_str(sb, speed)
	}
}

// ── Model picker ────────────────────────────────────────────────────────────

// Remote chats run `codex exec`, which keeps no goal.
@(private = "file")
codex_persistent_offered :: proc(app: ^App_State) -> bool {
	live := app_active_store_thread(app)
	if live == nil do return g_remote.machine == 0
	return len(live.host) == 0
}

// What the picker shows for `spec` in the open chat, or for the next new one. shown = false: not a
// Codex model, a remote chat, or one whose CLI lists Persistent as a reasoning level of its own.
codex_persistent_current :: proc(app: ^App_State, spec: Model_Spec) -> (shown, on: bool) {
	if spec.provider != .Codex || .Persistent in spec.efforts || !codex_persistent_offered(app) do return
	live := app_active_store_thread(app)
	if live == nil do return true, g_codex_persistent_draft
	if p := send_instant_find(&app.client, live.id); p != nil do return true, p.codex_persistent
	return true, live.codex_persistent
}

codex_persistent_toggle :: proc(app: ^App_State) {
	live := app_active_store_thread(app)
	if live == nil {
		g_codex_persistent_draft = !g_codex_persistent_draft
		return
	}
	if p := send_instant_find(&app.client, live.id); p != nil {
		p.codex_persistent = !p.codex_persistent // not created yet: goes with its first prompt
		return
	}
	on := !live.codex_persistent
	if daemon_client_connected(&app.client) do _ = daemon_client_set_codex_persistent(&app.client, live.id, on)
	live.codex_persistent = on // optimistic; the state broadcast confirms
}

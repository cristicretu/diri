package diri

// Move a live session to another machine: "Move to forge" on a session's menu or in ⌘K.
// The session keeps its branch, unpushed commits, staged / unstaged / untracked changes, its name
// and its place in the sidebar. "Move to this Mac" brings it back the same way. By kind:
//   terminal agent  the tab becomes the agent on the other machine, still a terminal. Claude and
//                   Codex carry their conversation and resume it; any other agent in the catalog
//                   starts a new one in the moved folder (its conversation file stays behind).
//   shell           a shell opens in the matching folder there.
//   chat            the same thread, row and history (the daemon on this Mac keeps those wherever
//                   turns run); its next turns run on the other machine (remote_chat.odin) in the
//                   moved folder. Claude / Codex conversations go along, with the chat's checkpoint
//                   refs; a conversation that can't (another account's, another model's) starts
//                   again there from the chat's history (build_effective_prompt). ACP agents run on
//                   this Mac only, so their chats don't offer it.
//
// How (../move does the packing and applying on both ends):
//   1. Prepare  (worker)  pack the source (here, or `move-out` on its host over a one-off ssh) and
//                         apply it on the target (here, or `move-in` on the target host). The target
//                         checks its tree first: a checkout with someone's changes is never touched.
//   2. Stop     (main)    only now the source agent is stopped (its terminal closed here, or Kill on
//                         its host; a chat's running turn is stopped).
//   3. Finish   (worker)  after the agent has exited, pack again (the turns and edits since step 1)
//                         and apply on the target, which accepts its own step-1 tree.
//   4. Switch   (main)    the row becomes the target session, started with the agent's resume
//                         arguments (agent_resume_args) in the target's cwd. A chat's thread is
//                         pointed at the target instead (`thread_move`, below).
// A failure in step 1 leaves the source running untouched and says why in one line. A failure in
// step 3 (rare: step 1 proved the way) starts the source again on its conversation.
//
// Remote ends use the helper Odin already installs (the host link brings it up first) and the same
// ssh options as the link, one ssh per step. Nothing runs between moves: no watcher, no polling.
//
// Coming back: when a session leaves a tree, the tree's fingerprint goes to ~/.diri-odin/moves.json;
// moving back into that tree replaces exactly those leftovers, and refuses if anything else changed.

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sysport/posix"
import mv "../move"
import rp "../rproto"

Move_Stage :: enum u8 {
	Idle,
	Preparing,
	Ready,     // the target is ready: the main thread stops the source
	Finishing,
	Done,
	Failed,         // before the source was stopped: it still runs
	Failed_Stopped, // after: the source is started again
}

Move_Job :: struct {
	stage:     Move_Stage, // atomic
	row_id:    string,
	src_host:  string, // "" = this Mac
	src_sid:   string,
	dst_host:  string,
	dst_label: string,
	src_label: string,
	agent:     Tui_Agent_Kind,
	agent_name: string, // what ../move knows it by: "Claude", "Codex", "Shell", …
	cwd:       string,
	conv:      string, // the source's conversation (restarting the source uses it)
	dst_conv:  string, // the one that arrived on the target ("" = start a new one there)
	origin:    string, // a chat on a host with no folder of its own: the host's checkout of this
	chat:      bool,   // a GUI chat thread (row id = thread id)
	chat_live: bool,   // its agent process was running: stopped at step 2
	checkpoints: string,
	origin_key: string, // the repository, for a chat's thread on a host
	pid:       i32,
	hint:      string,
	allow:     [dynamic]string,
	wt_root:   string,
	home:      string,
	src_conn:  ^Remote_Conn,
	dst_conn:  ^Remote_Conn,
	// worker results (read by the main thread after the stage changes)
	err:       string,
	res_cwd:   string,
	res_fp:    string,
	left_fp:   string,
	th:        ^thread.Thread,
}

g_move: Move_Job
g_move_ctx: runtime.Context
g_move_notice: struct {
	text: string,
	left: f32, // seconds it stays up (0 = while a move runs)
	chat: Sbsel_Id, // a project move can show its new folder beside this chat's title
	in_header: bool,
}
g_move_no_spawn: bool // tests: don't start agents after a move
g_move_spawn_env: []string // tests: extra environment for the moved session on a host
g_move_left: [dynamic]Move_Left // ~/.diri-odin/moves.json
g_move_left_loaded: bool

Move_Left :: struct {
	machine: string, // "" = this Mac
	fp:      string,
}

MOVE_LEFT_MAX :: 64

// Terminal sessions a move can start again on the other side: every catalog agent and the shell.
// (A custom command isn't known well enough to start it there.)
move_agent_ok :: proc(k: Tui_Agent_Kind) -> bool {
	return k != .Generic
}

// The chat thread behind row `a` (nil = not a chat, or no state yet).
move_chat_thread :: proc(app: ^App_State, a: ^Agent_Thread) -> ^Store_Thread {
	if row_kind(a) != .Chat || !app.client.has_state do return nil
	ti := store_find_thread(&app.client.state, agent_id(a))
	return ti >= 0 ? &app.client.state.threads[ti] : nil
}

// The folder of a chat's project on this Mac.
@(private = "file")
move_chat_mac_cwd :: proc(app: ^App_State, a: ^Agent_Thread, st: ^Store_Thread) -> string {
	if len(st.host) == 0 && len(st.cwd) > 0 do return st.cwd
	if a.group >= 0 && a.group < app.group_count && app.groups[a.group].path_len > 0 {
		return strings.trim_right(string(app.groups[a.group].path_buf[:app.groups[a.group].path_len]), "/")
	}
	return st.cwd
}

// What ../move calls a chat's agent ("Claude" / "Codex" have conversations it can carry).
@(private = "file")
move_provider_agent :: proc(p: Agent_Provider) -> string {
	#partial switch p {
	case .Claude: return "Claude"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	}
	return "Chat"
}

move_busy :: proc() -> bool {
	return sync.atomic_load(&g_move.stage) != .Idle
}

// The session's machine: 0 = this Mac, i+1 = hosts[i]; -1 = can't be moved.
move_source_machine :: proc(app: ^App_State, a: ^Agent_Thread) -> int {
	td := row_terminal(a)
	if a.archived || (td != nil && td.wt_pending) do return -1
	if row_kind(a) == .Chat {
		st := move_chat_thread(app, a)
		if st == nil || model_spec_by_id(st.model_id).provider == .Acp do return -1 // ACP runs on this Mac only
		if len(st.host) == 0 do return len(move_chat_mac_cwd(app, a, st)) > 0 ? 0 : -1
		hi := remote_host_index(st.host)
		return hi >= 0 ? hi + 1 : -1
	}
	if td == nil || !move_agent_ok(td.agent) || td.d1_sid_len > 0 do return -1
	if !remote_agent_is(a) do return 0
	ri := remote_record_index(remote_agent_sid(a))
	if ri < 0 || len(g_remote.records[ri].d1) > 0 || g_remote.records[ri].end_kind != .None do return -1
	hi := remote_host_index(g_remote.records[ri].host)
	return hi >= 0 ? hi + 1 : -1
}

move_machine_label :: proc(loc: Locale, m: int) -> string {
	if m == 0 do return MOVE_STRINGS[loc][.This_Mac]
	return g_remote.hosts[m - 1].name
}

Move_Str :: enum u8 {
	Move_To,
	This_Mac,
	Moving,
	Failed,
	Closed,
	Offline,
}

MOVE_WINDOWS :: "Moving sessions to or from a Windows computer isn't supported yet"

MOVE_STRINGS := [Locale][Move_Str]string {
	.EN = {
		.Move_To = "Move to %s",
		.This_Mac = "this Mac",
		.Moving = "Moving to %s…",
		.Failed = "Couldn't move to %s. %s",
		.Closed = "The session was closed",
		.Offline = "Can't reach %s",
	},
	.ES = {
		.Move_To = "Mover a %s",
		.This_Mac = "este Mac",
		.Moving = "Moviendo a %s…",
		.Failed = "No se pudo mover a %s. %s",
		.Closed = "La sesión se cerró",
		.Offline = "No se puede conectar con %s",
	},
	.ZH = {
		.Move_To = "移到%s",
		.This_Mac = "这台 Mac",
		.Moving = "正在移到%s…",
		.Failed = "无法移到%s。%s",
		.Closed = "会话已关闭",
		.Offline = "无法连接 %s",
	},
	.JA = {
		.Move_To = "%s へ移動",
		.This_Mac = "この Mac",
		.Moving = "%s へ移動中…",
		.Failed = "%s へ移動できませんでした。%s",
		.Closed = "セッションは閉じられました",
		.Offline = "%s に接続できません",
	},
	.KO = {
		.Move_To = "%s(으)로 이동",
		.This_Mac = "이 Mac",
		.Moving = "%s(으)로 이동 중…",
		.Failed = "%s(으)로 이동하지 못했습니다. %s",
		.Closed = "세션이 닫혔습니다",
		.Offline = "%s에 연결할 수 없습니다",
	},
}

// ── Entry points ─────────────────────────────────────────────────────────────

// Context menu: one "Move to <machine>" per other machine.
move_ctx_items :: proc(app: ^App_State, idx: int, out: []Ctx_Menu_Item, n: ^int) {
	if idx < 0 || idx >= app.agent_count || move_busy() do return
	src := move_source_machine(app, &app.agents[idx])
	if src < 0 do return
	for m in 0 ..= len(g_remote.hosts) {
		if m == src || n^ >= len(out) do continue
		out[n^] = Ctx_Menu_Item{action = .Move_Session, label = fmt.tprintf(MOVE_STRINGS[app.locale][.Move_To], move_machine_label(app.locale, m)), arg = m}
		n^ += 1
	}
}

// ⌘K: the same for the open session.
move_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n: int) -> int {
	n := n
	idx := app.active_agent
	if idx < 0 || idx >= app.agent_count || move_busy() do return n
	src := move_source_machine(app, &app.agents[idx])
	if src < 0 do return n
	for m in 0 ..= len(g_remote.hosts) {
		if m == src || n >= len(out) do continue
		lbl := fmt.tprintf(MOVE_STRINGS[app.locale][.Move_To], move_machine_label(app.locale, m))
		if !contains_ci(lbl, query) do continue
		out[n] = Cmd_Entry{kind = .Move_Session, agent_idx = idx, label = lbl, search_idx = m}
		n += 1
	}
	return n
}

// Starts moving row `idx` to machine `dst` (0 = this Mac, i+1 = hosts[i]).
move_start :: proc(app: ^App_State, idx: int, dst: int) -> bool {
	if idx < 0 || idx >= app.agent_count || move_busy() do return false
	a := &app.agents[idx]
	src := move_source_machine(app, a)
	if src < 0 || dst == src || dst < 0 || dst > len(g_remote.hosts) do return false
	move_left_load()
	job := &g_move
	job^ = {}
	job.row_id = strings.clone(agent_id(a))
	job.agent = row_term_agent(a)
	job.agent_name = fmt.aprint(row_term_agent(a))
	job.home = strings.clone(os.get_env("HOME", context.temp_allocator))
	job.dst_label = strings.clone(move_machine_label(app.locale, dst))
	job.src_label = strings.clone(move_machine_label(app.locale, src))
	if dst > 0 {
		job.dst_host = strings.clone(g_remote.hosts[dst - 1].name)
		job.dst_conn = g_remote.conns[dst - 1]
	} else {
		job.wt_root = fmt.aprintf("%s/worktrees", diri_data_dir(context.temp_allocator))
	}
	for l in g_move_left do if l.machine == job.dst_host do append(&job.allow, strings.clone(l.fp))

	if row_kind(a) == .Chat {
		st := move_chat_thread(app, a)
		prov := model_spec_by_id(st.model_id).provider
		job.chat = true
		delete(job.agent_name)
		job.agent_name = strings.clone(move_provider_agent(prov))
		job.conv = strings.clone(thread_provider_sid(st, prov))
		job.chat_live = st.running || st.live_ok
		job.checkpoints = fmt.aprintf("%s/%s", CHECKPOINT_REF_PREFIX, checkpoint_ref_component(st.id))
		if src == 0 {
			job.cwd = strings.clone(move_chat_mac_cwd(app, a, st))
		} else {
			job.src_host = strings.clone(st.host)
			job.src_conn = remote_host_conn(st.host)
			job.cwd = strings.clone(st.remote_cwd)
			job.origin = strings.clone(st.origin)
			if dst == 0 do job.hint = strings.clone(move_chat_mac_cwd(app, a, st))
		}
	} else if src == 0 {
		cwd, pid, conv := move_local_facts(app, a)
		job.cwd = strings.clone(cwd)
		job.pid = pid
		job.conv = strings.clone(conv)
	} else {
		rec := &g_remote.records[remote_record_index(remote_agent_sid(a))]
		job.src_host = strings.clone(rec.host)
		job.src_sid = strings.clone(rec.sid)
		job.src_conn = remote_host_conn(rec.host)
		job.conv = strings.clone(rec.conv)
		job.cwd = strings.clone(rec.cwd)
		if cn := job.src_conn; cn != nil {
			sync.mutex_lock(&cn.mu)
			for f in cn.fgs do if f.sid == rec.sid {
				job.pid = f.pid
				if len(f.cwd) > 0 {
					delete(job.cwd)
					job.cwd = strings.clone(f.cwd)
				}
			}
			if len(job.cwd) == 0 {
				for l in cn.listed do if l.sid == rec.sid && len(l.cwd) > 0 do job.cwd = strings.clone(l.cwd)
			}
			sync.mutex_unlock(&cn.mu)
		}
		if dst == 0 do job.hint = strings.clone(rec.project) // this Mac's checkout of the project
	}
	if len(job.cwd) == 0 && len(job.origin) == 0 {
		move_fail_now(app, "Open the session once first, so its folder is known")
		return true
	}
	delete(g_move_notice.text)
	g_move_notice = {text = fmt.aprintf(MOVE_STRINGS[app.locale][.Moving], job.dst_label)}
	sync.atomic_store(&job.stage, Move_Stage.Preparing)
	g_move_ctx = context
	g_move_ctx.allocator = runtime.heap_allocator()
	job.th = thread.create_and_start_with_poly_data(job, move_worker_prepare, g_move_ctx)
	sbg_mark_dirty(app, false)
	return true
}

// Where a local session runs and which conversation it is in right now.
@(private = "file")
move_local_facts :: proc(app: ^App_State, a: ^Agent_Thread) -> (cwd: string, pid: i32, conv: string) {
	cwd = row_cwd(a)
	conv = row_resume_id(a)
	if len(cwd) == 0 && a.group >= 0 && a.group < app.group_count do cwd = string(app.groups[a.group].path_buf[:app.groups[a.group].path_len])
	if ts := app_term_for_agent(app, find_agent_idx_by_id(app, agent_id(a))); ts != nil && ts.pid > 0 do pid = ts.pid
	if len(g_dterm_sock) > 0 && len(row_dterm_id(a)) > 0 {
		reply := dterm_request(g_dterm_sock, `{"op":"term_list"}`, context.temp_allocator)
		if v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator); err == .None {
			root, _ := v.(json.Object)
			arr, _ := root["terms"].(json.Array)
			for e in arr {
				o := e.(json.Object) or_continue
				if json_obj_str(o, "id", "") != row_dterm_id(a) do continue
				if c := json_obj_str(o, "cwd", ""); len(c) > 0 do cwd = c
				if r := json_obj_str(o, "resume", ""); len(r) > 0 do conv = r
				if json_obj_bool(o, "running", false) do pid = i32(json_obj_i64(o, "pid", 0))
			}
		}
	}
	if pid > 1 {
		home := len(g_dup_claude_home) > 0 ? g_dup_claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
		if live := tc_conversation(row_term_agent(a), pid, home); len(live) > 0 do conv = live
	}
	return
}

@(private = "file")
move_fail_now :: proc(app: ^App_State, why: string) {
	delete(g_move_notice.text)
	if why == fmt.tprintf(MOVE_STRINGS[.EN][.Offline], g_move.dst_label) {
		// "Can't reach forge" says it all; "Couldn't move to forge. Can't reach forge" names it twice.
		g_move_notice.text = fmt.aprintf(MOVE_STRINGS[app.locale][.Offline], g_move.dst_label)
	} else {
		g_move_notice.text = fmt.aprintf(MOVE_STRINGS[app.locale][.Failed], g_move.dst_label, why)
	}
	g_move_notice.left = 8
	move_job_free()
}

// ── Worker ───────────────────────────────────────────────────────────────────

@(private = "file")
move_worker_prepare :: proc(job: ^Move_Job) {
	move_worker(job, false)
}

@(private = "file")
move_worker_finish :: proc(job: ^Move_Job) {
	move_worker(job, true)
}

// One pass: pack the source, apply on the target. `final`: the agent was stopped; wait for it,
// and the target accepts the tree the first pass left.
@(private = "file")
move_worker :: proc(job: ^Move_Job, final: bool) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		move_worker_end(job, final, "Out of memory")
		return
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	for cn in ([]^Remote_Conn{job.src_conn, job.dst_conn}) {
		if cn == nil do continue
		if err := move_link_up(cn); len(err) > 0 {
			move_worker_end(job, final, err)
			return
		}
		if remote_conn_is_windows(cn) {
			move_worker_end(job, final, MOVE_WINDOWS)
			return
		}
	}

	// The source's pack.
	p: mv.Pack
	if final && job.chat_live do time.sleep(1500 * time.Millisecond) // the stopped turn's last lines
	if len(job.src_host) == 0 {
		if final && job.pid > 1 {
			for _ in 0 ..< 50 { // up to 5 s for the agent to write its last line and exit
				if posix.kill(posix.pid_t(job.pid), posix.Signal(0)) != .OK do break
				time.sleep(100 * time.Millisecond)
			}
		}
		perr: string
		p, perr = mv.pack(job.cwd, job.agent_name, job.conv, job.home, job.checkpoints)
		if len(perr) > 0 {
			move_worker_end(job, final, perr)
			return
		}
	} else {
		req := mv.Request{cwd = job.cwd, origin = job.origin, checkpoints = job.checkpoints, agent = job.agent_name, conv = job.conv, pid = job.pid, wait_pid = final}
		input := make([dynamic]u8)
		mv.encode(&input, &req, nil)
		out, err := move_ssh(job.src_host, "move-out", input[:])
		if len(err) > 0 {
			move_worker_end(job, final, err)
			return
		}
		i := strings.index(string(out), "DIRI-PACK\n")
		if i < 0 {
			move_worker_end(job, final, move_err_line(out, job.src_label))
			return
		}
		ok: bool
		_, _, p, _, ok = mv.decode(out[i + len("DIRI-PACK\n"):])
		if !ok {
			move_worker_end(job, final, "The session's state didn't arrive whole")
			return
		}
	}
	if !final && mv.conv_id_ok(p.meta.conv) && p.meta.conv != job.conv {
		conv := strings.clone(p.meta.conv, runtime.heap_allocator()) // the conversation as of now
		delete(job.conv, runtime.heap_allocator())
		job.conv = conv
	}
	// The target resumes only a conversation that arrived; any other agent starts a new one there.
	delete(job.dst_conv, runtime.heap_allocator())
	job.dst_conv = strings.clone(p.meta.conv, runtime.heap_allocator())
	delete(job.origin_key, runtime.heap_allocator())
	job.origin_key = strings.clone(p.meta.origin_key, runtime.heap_allocator())

	// The target.
	// The final pass goes to the tree the first one made, and may replace exactly that.
	req := mv.Request{hint = job.hint, allow = job.allow[:], wt_root = job.wt_root}
	if final {
		req.hint = job.res_cwd
		req.allow = []string{job.res_fp}
	}
	res: mv.Result
	if len(job.dst_host) == 0 {
		uerr: string
		res, uerr = mv.unpack(&p, &req, job.home, nil)
		if len(uerr) > 0 {
			move_worker_end(job, final, uerr)
			return
		}
	} else {
		input := make([dynamic]u8)
		mv.encode(&input, &req, &p)
		out, err := move_ssh(job.dst_host, "move-in", input[:])
		if len(err) > 0 {
			move_worker_end(job, final, err)
			return
		}
		s := string(out)
		i := strings.index(s, "DIRI-MOVED ")
		if i < 0 {
			move_worker_end(job, final, move_err_line(out, job.dst_label))
			return
		}
		line := s[i + len("DIRI-MOVED "):]
		if j := strings.index_byte(line, '\n'); j >= 0 do line = line[:j]
		if json.unmarshal(transmute([]u8)line, &res) != nil || len(res.cwd) == 0 {
			move_worker_end(job, final, "The other machine's answer didn't arrive whole")
			return
		}
	}
	delete(job.res_cwd, runtime.heap_allocator())
	delete(job.res_fp, runtime.heap_allocator())
	job.res_cwd = strings.clone(res.cwd, runtime.heap_allocator())
	job.res_fp = strings.clone(res.fp, runtime.heap_allocator())
	if final do job.left_fp = strings.clone(p.meta.fp, runtime.heap_allocator())
	move_worker_end(job, final, "")
}

@(private = "file")
move_worker_end :: proc(job: ^Move_Job, final: bool, err: string) {
	if len(err) > 0 do job.err = strings.clone(err, runtime.heap_allocator())
	next: Move_Stage = len(err) > 0 ? (final ? .Failed_Stopped : .Failed) : (final ? .Done : .Ready)
	sync.atomic_store(&job.stage, next)
	remote_request_render()
}

// "DIRI-MOVE-ERR <sentence>" from a helper's output, else a plain fallback.
@(private = "file")
move_err_line :: proc(out: []u8, machine: string) -> string {
	s := string(out)
	if i := strings.index(s, "DIRI-MOVE-ERR "); i >= 0 {
		l := s[i + len("DIRI-MOVE-ERR "):]
		if j := strings.index_byte(l, '\n'); j >= 0 do l = l[:j]
		return strings.clone(strings.trim_space(l))
	}
	return fmt.tprintf("Diri on %s didn't answer", machine)
}

// Brings the host link up (bootstrapping the helper if needed) before a one-off ssh uses it.
@(private = "file")
move_link_up :: proc(cn: ^Remote_Conn) -> string {
	remote_conn_hold(cn, 120_000)
	remote_conn_kick(cn) // a user action: try now, whatever the back-off said
	retried := remote_conn_state(cn) != .Offline
	for i in 0 ..< 900 { // up to 90 s: a first connection may upload the helper
		remote_conn_hold(cn, 120_000)
		st := remote_conn_state(cn)
		if st == .Online do return ""
		if st != .Offline {
			retried = true
		} else if retried || i > 30 || cn.fatal {
			break // it tried again and gave up
		}
		time.sleep(100 * time.Millisecond)
	}
	return fmt.tprintf(MOVE_STRINGS[.EN][.Offline], cn.name)
}

// Runs the installed helper's `cmd` on `host` with `input` on its stdin; returns its stdout.
move_ssh :: proc(host, cmd: string, input: []u8) -> (out: []u8, err: string) {
	arts := remote_load_artifacts()
	if len(arts) == 0 do return nil, "Diri's host helper isn't built"
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `sh -c 'f="$HOME/.diri-odin-host/bin/diri-odin-host-%s"; if [ -x "$f" ]; then s=$( (sha256sum "$f" || shasum -a 256 "$f") 2>/dev/null | cut -c1-64); case "$s" in `, arts[0].build)
	for a, i in arts {
		if i > 0 do strings.write_byte(&sb, '|')
		strings.write_string(&sb, a.sha)
	}
	fmt.sbprintf(&sb, `) exec "$f" %s;; esac; fi; echo "DIRI-MOVE-ERR Diri on this host needs to reconnect first"'`, cmd == "move-in" ? "move-in" : "move-out")
	pid, fd, efd, ok := remote_spawn_proc(remote_ssh_argv(host, strings.to_string(sb)))
	if !ok do return nil, "Couldn't start ssh"
	defer {
		posix.close(fd)
		posix.close(efd)
		st: c.int
		posix.waitpid(pid, &st, {})
	}
	// Write everything, then half-close: the helper reads to the end before it answers.
	off := 0
	for off < len(input) {
		rem := input[off:]
		n := posix.write(fd, raw_data(rem), c.size_t(len(rem)))
		if n > 0 {
			off += int(n)
			continue
		}
		e := posix.errno()
		if n < 0 && e == .EINTR do continue
		if n < 0 && (e == .EAGAIN || e == .EWOULDBLOCK) {
			pfd := posix.pollfd{fd = fd, events = {.OUT}}
			if posix.poll(&pfd, 1, 60_000) <= 0 do return nil, fmt.tprintf("The connection to %s stopped answering", host)
			continue
		}
		return nil, fmt.tprintf("The connection to %s closed", host)
	}
	shutdown(c.int(fd), 1)
	buf := make([dynamic]u8)
	chunk: [64 * 1024]u8
	deadline := time.tick_add(time.tick_now(), 15 * time.Minute)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		pfd := [2]posix.pollfd{{fd = fd, events = {.IN}}, {fd = efd, events = {.IN}}}
		if posix.poll(&pfd[0], 2, 1000) <= 0 do continue
		if .IN in pfd[1].revents || .HUP in pfd[1].revents {
			_ = posix.read(efd, &chunk[0], len(chunk)) // ssh's own messages: drained, not shown
		}
		if pfd[0].revents == {} do continue
		n := posix.read(fd, &chunk[0], len(chunk))
		if n > 0 {
			append(&buf, ..chunk[:n])
			if len(buf) > mv.MAX_STREAM do return nil, "The session is too large to move"
			continue
		}
		if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do continue
		return buf[:], ""
	}
	posix.kill(pid, .SIGKILL)
	return nil, fmt.tprintf("The connection to %s took too long", host)
}

// ── Main thread ──────────────────────────────────────────────────────────────

// Once per frame (remote_tick): one atomic load while nothing moves.
move_tick :: proc(app: ^App_State) {
	job := &g_move
	switch sync.atomic_load(&job.stage) {
	case .Idle, .Preparing, .Finishing:
		return
	case .Ready:
		move_join()
		idx := find_agent_idx_by_id(app, job.row_id)
		if idx < 0 {
			move_fail_now(app, MOVE_STRINGS[app.locale][.Closed])
			return
		}
		if job.chat {
			if job.chat_live do daemon_client_stop_thread(&app.client, job.row_id)
		} else {
			move_stop_source(app, idx)
		}
		sync.atomic_store(&job.stage, Move_Stage.Finishing)
		job.th = thread.create_and_start_with_poly_data(job, move_worker_finish, g_move_ctx)
	case .Done:
		move_join()
		move_left_note(job.src_host, job.left_fp)
		if job.chat {
			move_chat_switch(app, job)
		} else if idx := find_agent_idx_by_id(app, job.row_id); idx >= 0 {
			if len(job.dst_host) > 0 {
				move_to_remote_row(app, idx, job.dst_host, job.res_cwd, job.agent, job.dst_conv)
			} else {
				move_to_local_row(app, idx, job.res_cwd, job.agent, job.dst_conv)
			}
		}
		if len(job.src_host) > 0 && !job.chat do move_forget_remote(job.src_sid)
		delete(g_move_notice.text)
		g_move_notice = {}
		move_job_free()
		sbg_mark_dirty(app, true)
	case .Failed:
		move_join()
		move_fail_now(app, job.err)
	case .Failed_Stopped:
		move_join()
		if job.chat {
			// Nothing to start again: the chat stays where it was; its next message runs there.
		} else if idx := find_agent_idx_by_id(app, job.row_id); idx >= 0 {
			a := &app.agents[idx]
			if len(job.src_host) == 0 {
				if td := row_terminal(a); td != nil do td.resume_len = copy(td.resume_buf[:], job.conv)
				if !g_move_no_spawn do _ = ensure_terminal_spawned(app, idx)
			} else {
				move_forget_remote(job.src_sid)
				move_to_remote_row(app, idx, job.src_host, job.cwd, job.agent, job.conv)
			}
		}
		move_fail_now(app, job.err)
		sbg_mark_dirty(app, true)
	}
}

@(private = "file")
move_join :: proc() {
	if g_move.th == nil do return
	thread.join(g_move.th)
	thread.destroy(g_move.th)
	g_move.th = nil
}

@(private = "file")
move_job_free :: proc() {
	job := &g_move
	move_join()
	delete(job.row_id); delete(job.src_host); delete(job.src_sid); delete(job.dst_host)
	delete(job.dst_label); delete(job.src_label); delete(job.cwd); delete(job.conv); delete(job.hint)
	delete(job.agent_name); delete(job.dst_conv); delete(job.origin); delete(job.checkpoints); delete(job.origin_key)
	for s in job.allow do delete(s)
	delete(job.allow)
	delete(job.wt_root); delete(job.home); delete(job.err); delete(job.res_cwd); delete(job.res_fp); delete(job.left_fp)
	job^ = {}
	sync.atomic_store(&job.stage, Move_Stage.Idle)
}

// True while a move owns this remote session: its ending is the move's, not an exit to show.
move_owns_sid :: proc(sid: string) -> bool {
	return move_busy() && len(g_move.src_sid) > 0 && g_move.src_sid == sid
}

// Stops the source agent. Local: its terminal is closed (in the daemon, when it runs there).
// Remote: the pane lets go of it and the host ends it.
@(private = "file")
move_stop_source :: proc(app: ^App_State, idx: int) {
	a := &app.agents[idx]
	if remote_agent_is(a) {
		sid := remote_agent_sid(a)
		move_drop_pane(app, a)
		if cn := remote_host_conn(g_move.src_host); cn != nil {
			remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(sid)})
			remote_conn_kick(cn)
		}
		return
	}
	if _, open := row_term_slot(a); !open && len(g_dterm_sock) > 0 && g_move.pid > 0 do _ = ensure_terminal_spawned(app, idx) // runs in the daemon unseen: attach to close it
	move_drop_pane(app, a)
}

@(private = "file")
move_drop_pane :: proc(app: ^App_State, a: ^Agent_Thread) {
	if ts := row_term(app, a); ts != nil {
		for l, i in g_remote.links do if l.app_fd == ts.master_fd {
			unordered_remove(&g_remote.links, i)
			break
		}
	}
	row_release(app, a)
}

// The host's session record goes; the host list never brings it back.
@(private = "file")
move_forget_remote :: proc(sid: string) {
	ri := remote_record_index(sid)
	if ri < 0 do return
	append(&g_remote.closed, strings.clone(sid))
	r := g_remote.records[ri]
	ordered_remove(&g_remote.records, ri)
	delete(r.sid); delete(r.host); delete(r.cwd); delete(r.project); delete(r.title); delete(r.parent); delete(r.d1); delete(r.conv)
	remote_save_sessions()
}

// The argv that resumes `conv` with `agent` (bare agent when there's none to resume).
move_resume_argv :: proc(agent: Tui_Agent_Kind, conv: string) -> []string {
	base := remote_argv_for(agent)
	if len(base) == 0 do return nil
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..base)
	if len(conv) > 0 do _ = agent_resume_args(agent, conv, &out)
	return out[:]
}

// Row `idx` becomes a new session on `host`: same name, place, project and parent.
move_to_remote_row :: proc(app: ^App_State, idx: int, host, cwd: string, agent: Tui_Agent_Kind, conv: string) {
	a := &app.agents[idx]
	hi := remote_host_index(host)
	if hi < 0 do return
	move_drop_pane(app, a)
	old_id := strings.clone(agent_id(a), context.temp_allocator)
	project := string(a.project_path_buf[:a.project_path_len])
	if len(project) == 0 && a.group >= 0 && a.group < app.group_count do project = strings.trim_right(string(app.groups[a.group].path_buf[:app.groups[a.group].path_len]), "/")
	sid := remote_new_sid()
	title := string(a.title_buf[:a.title_len])
	if len(title) == 0 do title = tui_agent_display_name(agent)
	r := Remote_Record{
		sid = sid, host = strings.clone(g_remote.hosts[hi].name), agent = agent, cwd = strings.clone(cwd),
		project = strings.clone(project), title = strings.clone(title), named = a.named,
		parent = strings.clone(string(a.parent_id_buf[:a.parent_id_len])), ts = a.sort_ts, touched = true,
		conv = strings.clone(conv),
	}
	append(&g_remote.records, r)
	argv := move_resume_argv(agent, conv)
	frame := make([dynamic]u8)
	env := make([dynamic]string, context.temp_allocator)
	append(&env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri")
	append(&env, ..g_move_spawn_env)
	remote_auth_prepare_tui(g_remote.conns[hi], g_remote.hosts[hi].name, agent, &env)
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = sid, agent = fmt.tprint(agent), title = r.title, argv = argv, cwd = cwd,
		env = env[:],
		cols = 96, rows = 30, flags = len(argv) > 0 ? rp.FLAG_RETURN_SHELL : 0,
	})
	remote_conn_push(g_remote.conns[hi], Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})
	remote_conn_kick(g_remote.conns[hi])
	remote_save_sessions()
	new_id := strings.concatenate({REMOTE_ID_PREFIX, sid}, context.temp_allocator)
	a.id_len = copy(a.id_buf[:], new_id)
	if td := row_terminal(a); td != nil {
		td.dterm_id_len = 0
		td.resume_len = 0
		td.agent = agent
		td.cwd_len = copy(td.cwd_buf[:], cwd)
	}
	a.project_path_len = copy(a.project_path_buf[:], project)
	move_row_renamed(app, old_id, new_id)
}

// Row `idx` becomes a local terminal resuming `conv` in `cwd`.
move_to_local_row :: proc(app: ^App_State, idx: int, cwd: string, agent: Tui_Agent_Kind, conv: string) {
	a := &app.agents[idx]
	move_drop_pane(app, a)
	old_id := strings.clone(agent_id(a), context.temp_allocator)
	new_id := strings.clone(term_row_new_id(a), context.temp_allocator)
	if td := row_terminal(a); td != nil {
		td.dterm_id_len = 0
		td.agent = agent
		td.cwd_len = copy(td.cwd_buf[:], cwd)
		td.resume_len = copy(td.resume_buf[:], conv)
	}
	if g := a.group; g >= 0 && g < app.group_count && a.project_path_len == 0 {
		a.project_path_len = copy(a.project_path_buf[:], strings.trim_right(string(app.groups[g].path_buf[:app.groups[g].path_len]), "/"))
	}
	move_row_renamed(app, old_id, new_id)
	if !g_move_no_spawn do _ = ensure_terminal_spawned(app, idx)
}

// A chat's thread now runs on the target: one line to the daemon, which keeps its history and row.
@(private = "file")
move_chat_switch :: proc(app: ^App_State, job: ^Move_Job) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"thread_move","thread_id":`)
	json_write_str(&sb, job.row_id)
	strings.write_string(&sb, `,"host":`)
	json_write_str(&sb, job.dst_host)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, job.res_cwd)
	strings.write_string(&sb, `,"origin":`)
	json_write_str(&sb, job.origin_key)
	strings.write_string(&sb, `,"agent":`)
	json_write_str(&sb, job.agent_name)
	strings.write_string(&sb, `,"conv":`)
	json_write_str(&sb, job.dst_conv)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// Daemon: `thread_move` {thread_id, host ("" = this Mac), cwd, origin, agent, conv}. The thread's
// turns run from now on in `cwd` on `host`; conversations that didn't come along are dropped, so the
// next turn there starts one from the chat's history (build_effective_prompt). An agent process
// still alive for the thread (between turns) ends: it runs on the machine the chat left.
move_daemon_thread :: proc(d: ^Daemon, obj: json.Object) {
	ti := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	host := strings.trim_space(json_obj_str(obj, "host", ""))
	cwd := json_obj_str(obj, "cwd", "")
	if ti < 0 || !path_abs(cwd) do return
	if len(host) > 0 && !remote_valid_target(host) do return
	th := &d.state.threads[ti]
	tid := strings.clone(th.id, context.temp_allocator)
	if daemon_find_job(d, tid) >= 0 {
		_ = daemon_supersede_active_job(d, tid)
		ti = store_find_thread(&d.state, tid)
		if ti < 0 do return
		th = &d.state.threads[ti]
		th.running = false
	}
	delete(th.host); delete(th.remote_cwd); delete(th.origin)
	th.host, th.remote_cwd, th.origin = "", "", ""
	if len(host) > 0 {
		th.host = strings.clone(host)
		th.remote_cwd = strings.clone(cwd)
		th.origin = strings.clone(json_obj_str(obj, "origin", ""))
		th.cwd_fixed = false
	} else {
		delete(th.cwd)
		th.cwd = strings.clone(cwd)
		th.cwd_fixed = true // the app sends the project's folder with each message; this one stays
	}
	bg_compact_cancel(d, th.id) // bg_compaction.odin
	delete(th.claude_sid); delete(th.codex_sid); delete(th.gemini_sid); delete(th.grok_sid); delete(th.fork_from_sid)
	th.claude_sid, th.codex_sid, th.gemini_sid, th.grok_sid, th.fork_from_sid = "", "", "", "", ""
	codex_revert_clear(th)
	codex_fork_forget(th)
	conv := json_obj_str(obj, "conv", "")
	if mv.conv_id_ok(conv) {
		switch json_obj_str(obj, "agent", "") {
		case "Claude": thread_set_provider_sid(th, .Claude, conv)
		case "Codex":  thread_set_provider_sid(th, .Codex, conv)
		}
	}
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// What the sidebar keeps under a row's id (visits, settled, snoozed) follows it to its new id.
@(private = "file")
move_row_renamed :: proc(app: ^App_State, old_id, new_id: string) {
	if v, ok := ui_view_get(&app.ui_view, old_id); ok {
		_ = ui_view_put(&app.ui_view, new_id, v)
		if k, _ := delete_key(&app.ui_view.entries, old_id); len(k) > 0 do delete(k, runtime.heap_allocator())
	}
	if app_active_thread_id(app) == old_id do app_set_active_thread_id(app, new_id)
}

// ── Trees left behind (~/.diri-odin/moves.json) ──────────────────────────────

@(private = "file")
move_left_path :: proc() -> string {
	if g_remote.no_persist do return ""
	return fmt.tprintf("%s/moves.json", diri_data_dir(context.temp_allocator))
}

@(private = "file")
move_left_load :: proc() {
	if g_move_left_loaded do return
	g_move_left_loaded = true
	path := move_left_path()
	if len(path) == 0 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	File :: struct {
		left: []Move_Left,
	}
	f: File
	if json.unmarshal(data, &f, allocator = context.temp_allocator) != nil do return
	for l in f.left do if len(l.fp) == 64 do append(&g_move_left, Move_Left{machine = strings.clone(l.machine), fp = strings.clone(l.fp)})
}

@(private = "file")
move_left_note :: proc(machine, fp: string) {
	if len(fp) == 0 do return
	move_left_load()
	for l in g_move_left do if l.machine == machine && l.fp == fp do return
	if len(g_move_left) >= MOVE_LEFT_MAX {
		delete(g_move_left[0].machine)
		delete(g_move_left[0].fp)
		ordered_remove(&g_move_left, 0)
	}
	append(&g_move_left, Move_Left{machine = strings.clone(machine), fp = strings.clone(fp)})
	path := move_left_path()
	if len(path) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"left":[`)
	for l, i in g_move_left {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"machine":`)
		json_write_str(&sb, l.machine)
		strings.write_string(&sb, `,"fp":`)
		json_write_str(&sb, l.fp)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	remote_write_file_bg(path, strings.to_string(sb))
}

// ── Notice ───────────────────────────────────────────────────────────────────

// One line under the pane's header, on a small pill so it reads over a terminal or a chat:
// "Moving to forge…" while it runs, why it couldn't for a few seconds after a failure.
move_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top: f32, dt: f32) -> bool {
	if len(g_move_notice.text) == 0 do return false
	if g_move_notice.left > 0 {
		g_move_notice.left -= dt
		if g_move_notice.left <= 0 {
			delete(g_move_notice.text)
			g_move_notice = {}
			return false
		}
	}
	if g_move_notice.in_header {
		g_move_notice.in_header = false
		return true
	}
	a := g_move_notice.left > 0 ? clamp(g_move_notice.left / 0.6, 0, 1) : f32(1)
	label := g_move_notice.text
	tw := min(measure_text(label, 12.5), sheet.w - 80)
	r := Rect{sheet.x + (sheet.w - tw - 28) * 0.5, top + 10, tw + 28, 28}
	bg := th.surfaces[4]
	bg[3] *= a
	bd := th.border_strong
	bd[3] *= a
	col := th.text
	col[3] *= a
	draw_rect(dl, r, bg, 14, bd, 1)
	draw_text_ellipsized(dl, label, r.x + 14, r, tw, 12.5, col, .Regular)
	return g_move_notice.left > 0
}

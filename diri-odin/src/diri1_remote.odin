package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import rp "../rproto"

// A Diri 1.0 session on another machine, as an Odin remote terminal on the same ssh destination.
//
// Nothing connects until the row is opened. Then the host runs D1_REMOTE_SH in a new remote
// terminal: if 1.0's own helper still runs the session there, it says so and waits (Return ends that
// one and continues here, Ctrl-C leaves it); otherwise it resumes the conversation in the session's
// folder. The spawn is idempotent on the host (same session id), so it is sent on every open: it
// finds the running one, or brings the session back after the host restarted.

// $1 1.0 session id, $2 folder, $3 program, $4 $5 account variable and folder, $6 Claude conversation
// id, $7 note for a new conversation, then the program's arguments. No program: the login shell.
D1_REMOTE_SH :: `
s=$1; d=$2; b=$3; k=$4; v=$5; c=$6; n=$7; shift 7
f="${DIRI_REMOTE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/diri}/sessions/$s/session.json"
alive() {
  [ -r "$f" ] || return 1
  j=$(tr -d ' \n\t' <"$f")
  h=$(printf %s "$j" | sed -n 's/.*"holderPid":\([0-9][0-9]*\).*/\1/p')
  p=$(printf %s "$j" | sed -n 's/.*"processState":{"state":"running","pid":\([0-9][0-9]*\).*/\1/p')
  [ -n "$h" ] && [ -n "$p" ] || return 1
  ps -o args= -p "$h" 2>/dev/null | grep -q __holder || return 1
  kill -0 "$p" 2>/dev/null
}
if alive; then
  printf 'This session is still running in Diri 1.0 on this machine.\nPress Return to end it there and continue here, or Ctrl-C to leave it running.\n'
  read -r x || exit 0
  if alive; then
    kill -TERM "$p" 2>/dev/null
    i=0
    while alive && [ $i -lt 20 ]; do i=$((i+1)); sleep 0.5; [ $i -eq 10 ] && kill -HUP "$p" 2>/dev/null; done
    if alive; then kill -KILL "$p" 2>/dev/null; sleep 1; fi
    if alive; then printf 'It could not be ended. Nothing was started here.\n'; exit 0; fi
  fi
fi
if [ -n "$d" ] && ! cd "$d" 2>/dev/null; then
  printf "This session's folder no longer exists on this machine: %s\n" "$d"
  exit 0
fi
[ -n "$b" ] || exec "${SHELL:-/bin/sh}" -l
case $v in "~/"*) v=$HOME/${v#??};; esac
if [ -n "$k" ] && [ -n "$v" ]; then
  unset CODEX_HOME CODEX_API_KEY OPENAI_API_KEY OPENAI_BASE_URL CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_OAUTH_TOKEN
  export "$k=$v"
fi
if [ -n "$c" ]; then
  w=--session-id
  for t in "$HOME"/.claude/projects/*/"$c.jsonl" "$v"/projects/*/"$c.jsonl"; do [ -f "$t" ] && w=--resume; done
  set -- "$w" "$c" "$@"
fi
if [ "$b" = pi ] && [ -d "$HOME/.diri/session-storage/$s" ]; then set -- --session-dir "$HOME/.diri/session-storage/$s" -c "$@"; n=; fi
[ -n "$n" ] && printf '%s\n\n' "$n"
if command -v "$b" >/dev/null 2>&1; then exec "$b" "$@"; fi
printf '%s is not installed on this machine.\n' "$b"
exit 127`

// The script's argv for a record's "d1" JSON. Empty when it isn't one.
d1_remote_argv :: proc(d1: string, agent: Tui_Agent_Kind, cwd: string) -> []string {
	if len(d1) == 0 do return nil
	v, err := json.parse(transmute([]u8)d1, allocator = context.temp_allocator)
	if err != .None do return nil
	o, ok := v.(json.Object)
	if !ok do return nil
	l := d1_launch_read(o)
	resume := json_obj_str(o, "resume", "")
	bin := l.bin
	if len(bin) == 0 do bin = string(term_manifest_binary(agent))
	k, dir, claude, note := "", l.cfg, "", ""
	cmd := make([dynamic]string, 0, 8, context.temp_allocator)
	if len(bin) > 0 {
		user := make([dynamic]string, 0, 8, context.temp_allocator)
		d1_strip_args(agent, l.args, &user)
		name := len(l.name) > 0 ? l.name : tui_agent_display_name(agent)
		#partial switch agent {
		case .Claude:
			if len(dir) > 0 do k = "CLAUDE_CONFIG_DIR"
			if diri1_is_safe_resume_id(resume) do claude = resume
			else do note = name
		case .Codex:
			if len(dir) > 0 do k = "CODEX_HOME"
			if !d1_resume_args(agent, resume, &cmd) do note = name
		case .Aider:
			append(&cmd, "--restore-chat-history")
		case:
			if len(l.rargs) > 0 do append(&cmd, ..l.rargs)
			else if !d1_resume_args(agent, resume, &cmd) do note = name
		}
		append(&cmd, ..user[:])
		if len(note) > 0 do note = fmt.tprintf("Diri 1.0 did not record which %s conversation this was, so this is a new one.", note)
	}
	out := make([dynamic]string, 0, 16, context.temp_allocator)
	append(&out, "/bin/sh", "-c", D1_REMOTE_SH, "diri", l.sid, cwd, bin, k, dir, claude, note)
	append(&out, ..cmd[:])
	return out[:]
}

// Row for an entry on another machine (d1_row_make).
d1_remote_row :: proc(app: ^App_State, r: ^D1_Row) -> int {
	sid := d1_term_id(r.h)
	ri := remote_record_index(sid)
	if ri < 0 {
		if d1_remote_host(r.host) < 0 do return -1
		sb := strings.builder_make(context.temp_allocator)
		d1_launch_write(&sb, &r.launch)
		js := strings.to_string(sb)
		rs := strings.builder_make(context.temp_allocator)
		strings.write_string(&rs, js[:len(js) - 1])
		strings.write_string(&rs, `,"resume":`)
		json_write_str(&rs, r.resume)
		strings.write_byte(&rs, '}')
		parent := ""
		if p := d1_row_find(&app.d1_rows, d1_sid_hash(r.parent)); len(r.parent) > 0 && p != nil do parent = len(p.host) > 0 ? fmt.tprintf("r:%s", d1_term_id(p.h)) : d1_row_id(p.h)
		hi := remote_host_index(r.host)
		append(&g_remote.records, Remote_Record{
			sid = strings.clone(sid), host = strings.clone(hi >= 0 ? g_remote.hosts[hi].name : r.host), agent = r.agent,
			cwd = strings.clone(r.cwd), project = strings.clone(d1_remote_project(app, r.pname)), title = strings.clone(d1_one_line(r.title)),
			parent = strings.clone(parent), ts = r.ts, d1 = strings.clone(strings.to_string(rs)),
		})
		remote_save_sessions()
		ri = len(g_remote.records) - 1
	}
	return remote_make_row(app, g_remote.records[ri], false)
}

// 1.0 listed a folder on another machine as its own project. Here a remote session sits in the
// project it belongs to, so it goes under the only one with that name, if there is one.
@(private = "file")
d1_remote_project :: proc(app: ^App_State, name: string) -> string {
	at := -1
	for g in 0 ..< app.group_count {
		if len(name) == 0 || string(app.groups[g].name_buf[:app.groups[g].name_len]) != name || app.groups[g].path_len == 0 do continue
		if at >= 0 do return ""
		at = g
	}
	return at < 0 ? "" : strings.trim_right(string(app.groups[at].path_buf[:app.groups[at].path_len]), "/")
}

// The host, added if needed without connecting to it.
d1_remote_host :: proc(name: string) -> int {
	if !remote_valid_target(name) do return -1
	if hi := remote_host_index(name); hi >= 0 do return hi
	append(&g_remote.hosts, Remote_Host_Entry{name = strings.clone(name), added = diri_now_unix()})
	append(&g_remote.conns, remote_conn_start(name, lazy = true))
	append(&g_remote.list_seen, 0)
	remote_save_hosts()
	if !g_remote.no_persist do remote_dedupe_start() // the same machine under another name
	return len(g_remote.hosts) - 1
}

// remote_ensure_terminal, before it attaches.
d1_remote_start :: proc(cn: ^Remote_Conn, rec: ^Remote_Record) {
	argv := d1_remote_argv(rec.d1, rec.agent, rec.cwd)
	if len(argv) == 0 do return
	frame := make([dynamic]u8)
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = rec.sid, agent = fmt.tprint(rec.agent), title = rec.title, argv = argv,
		env = {"TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri"},
		cols = 96, rows = 30, flags = rp.FLAG_RETURN_SHELL,
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone(rec.sid), frame = frame[:]})
}

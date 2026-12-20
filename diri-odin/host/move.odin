package main

// `move-in` / `move-out`: this host's end of moving a session between machines (../move). The app
// runs each through its own `ssh -T` (like the helper upload), so frames on the session link are
// never held up by a repository's worth of bytes.
//   move-in   stdin: a request + a pack. Applies it under $HOME; prints one line:
//             "DIRI-MOVED {cwd, fp}" or "DIRI-MOVE-ERR <sentence>"
//   move-out  stdin: a request (cwd or origin, agent, conversation, pid, checkpoint refs). Prints "DIRI-PACK" and the pack,
//             or "DIRI-MOVE-ERR <sentence>". With wait_pid it first waits for the agent to exit.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:time"
import mv "../move"

@(private = "file")
read_stdin :: proc() -> []u8 {
	data := make([dynamic]u8)
	fd := stdin_fd()
	buf: [64 * 1024]u8
	for {
		n := posix.read(fd, &buf[0], len(buf))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&data, ..buf[:n])
		if len(data) > mv.MAX_STREAM do break
	}
	return data[:]
}

@(private = "file")
say :: proc(line: string) {
	l := strings.concatenate({line, "\n"}, context.temp_allocator)
	write_all(stdout_fd(), transmute([]u8)l)
}

move_in_main :: proc() -> int {
	when ODIN_OS == .Windows {
		say("DIRI-MOVE-ERR Moving sessions to or from a Windows computer isn't supported yet")
		return 0
	}
	private_files()
	data := read_stdin()
	req, has_req, p, has_pack, ok := mv.decode(data)
	if !ok || !has_req || !has_pack {
		say("DIRI-MOVE-ERR The session's state didn't arrive whole")
		return 0
	}
	res, err := mv.unpack(&p, &req, home_dir(), find_repo)
	if len(err) > 0 {
		say(strings.concatenate({"DIRI-MOVE-ERR ", err}, context.temp_allocator))
		return 0
	}
	js, _ := json.marshal(res, allocator = context.temp_allocator)
	say(strings.concatenate({"DIRI-MOVED ", string(js)}, context.temp_allocator))
	return 0
}

move_out_main :: proc() -> int {
	when ODIN_OS == .Windows {
		say("DIRI-MOVE-ERR Moving sessions to or from a Windows computer isn't supported yet")
		return 0
	}
	data := read_stdin()
	req, has_req, _, _, ok := mv.decode(data)
	if !ok || !has_req || (len(req.cwd) == 0 && len(req.origin) == 0) {
		say("DIRI-MOVE-ERR The request didn't arrive whole")
		return 0
	}
	home := home_dir()
	cwd := req.cwd
	if len(cwd) == 0 { // a chat whose folder this host picks: its checkout of the repository
		cwd = find_repo(req.origin)
		if len(cwd) == 0 {
			say("DIRI-MOVE-ERR There's no copy of this repository there")
			return 0
		}
	}
	conv := req.conv
	if req.wait_pid && req.pid > 1 {
		for _ in 0 ..< 100 { // up to 10 s for the agent to write its last line and exit
			if !pid_alive(req.pid) do break
			time.sleep(100 * time.Millisecond)
		}
	} else if live := live_conv(req.agent, req.pid, home); len(live) > 0 {
		conv = live // Claude starts another conversation on /clear; Codex names its own
	}
	p, err := mv.pack(cwd, req.agent, conv, home, req.checkpoints)
	if len(err) > 0 {
		say(strings.concatenate({"DIRI-MOVE-ERR ", err}, context.temp_allocator))
		return 0
	}
	out := make([dynamic]u8)
	append(&out, "DIRI-PACK\n")
	mv.encode(&out, nil, &p)
	write_all(stdout_fd(), out[:])
	return 0
}

// The conversation the agent with process `pid` is in right now ("" = can't tell).
@(private = "file")
live_conv :: proc(agent: string, pid: i32, home: string) -> string {
	if pid <= 1 do return ""
	switch agent {
	case "Claude":
		return mv.claude_conv_of_pid(home, pid)
	case "Codex":
		when ODIN_OS == .Linux {
			// The rollout file the agent (or the program it started) has open.
			pids := make([dynamic]i32, context.temp_allocator)
			append(&pids, pid)
			if kids, err := os.read_entire_file_from_path(fmt.tprintf("/proc/%d/task/%d/children", pid, pid), context.temp_allocator); err == nil {
				rest := string(kids)
				for f in strings.fields_iterator(&rest) do append(&pids, i32(parse_i64(f)))
			}
			for p in pids {
				dir := fmt.tprintf("/proc/%d/fd", p)
				ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
				if err != nil do continue
				for e in ents {
					target, lerr := os.read_link(fmt.tprintf("%s/%s", dir, e.name), context.temp_allocator)
					if lerr != nil do continue
					if id := mv.codex_rollout_id(target); len(id) > 0 do return strings.clone(id)
				}
			}
		}
	}
	return ""
}

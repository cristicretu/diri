package main

// diri-odin-host: the helper Diri Odin bootstraps onto an SSH host (Linux, macOS, Windows).
//   serve   framed protocol on stdin/stdout (the app's one `ssh -T` per host)
//   holder  per-terminal PTY owner (spawned by serve; reads its spec from stdin, on Windows from
//           the socket named after it)
//   probe   one line: name, build, protocol, os, arch
//   move-in / move-out   a session moving here / away from here (move.odin)
// Build: diri-odin/host/build.sh (cross-compiles Linux and Windows with zig cc).

import "core:fmt"
import "core:os"
import rp "../rproto"

BUILD_ID :: #config(BUILD_ID, "00000000dev00000")

main :: proc() {
	cmd := len(os.args) > 1 ? os.args[1] : ""
	switch cmd {
	case "serve":
		// Where no script says it first (Windows): the frames start after this line.
		if len(os.args) > 2 && os.args[2] == "ready" do write_all(stdout_fd(), transmute([]u8)string("DIRI-READY\n"))
		os.exit(serve_main())
	case "holder":
		os.exit(holder_main())
	case "move-in": // move.odin
		os.exit(move_in_main())
	case "move-out":
		os.exit(move_out_main())
	case "agents": // stats_windows.odin: what a fork does elsewhere
		when ODIN_OS == .Windows do os.exit(agents_main())
	case "probe", "version":
		fmt.printf("diri-odin-host %s %d.%d %s %s\n", BUILD_ID, rp.MAJOR, rp.MINOR,
			HOST_OS, ODIN_ARCH == .amd64 ? "amd64" : "arm64")
	case:
		fmt.eprintln("usage: diri-odin-host serve | holder | probe | move-in | move-out")
		os.exit(2)
	}
}

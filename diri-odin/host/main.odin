package main

// diri-odin-host: the Linux (and macOS) helper Diri Odin bootstraps onto an SSH host.
//   serve   framed protocol on stdin/stdout (the app's one `ssh -T` per host)
//   holder  per-terminal PTY owner (spawned by serve; reads its spec from stdin)
//   probe   one line: name, build, protocol, os, arch
//   move-in / move-out   a session moving here / away from here (move.odin)
// Build: diri-odin/host/build.sh (cross-compiles linux amd64/arm64 with zig cc, static musl).

import "core:fmt"
import "core:os"
import rp "../rproto"

BUILD_ID :: #config(BUILD_ID, "00000000dev00000")

main :: proc() {
	cmd := len(os.args) > 1 ? os.args[1] : ""
	switch cmd {
	case "serve":
		os.exit(serve_main())
	case "holder":
		os.exit(holder_main())
	case "move-in": // move.odin
		os.exit(move_in_main())
	case "move-out":
		os.exit(move_out_main())
	case "probe", "version":
		fmt.printf("diri-odin-host %s %d.%d %s %s\n", BUILD_ID, rp.MAJOR, rp.MINOR,
			ODIN_OS == .Linux ? "linux" : "darwin", ODIN_ARCH == .amd64 ? "amd64" : "arm64")
	case:
		fmt.eprintln("usage: diri-odin-host serve | holder | probe | move-in | move-out")
		os.exit(2)
	}
}
